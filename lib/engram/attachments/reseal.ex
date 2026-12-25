defmodule Engram.Attachments.Reseal do
  @moduledoc """
  Moves one attachment from format 1 (the whole object under the user's DEK,
  which only the server can open) to format 2 (segments under the file's own
  key, which a client may download and open itself). The bytes, the
  `content_hash`, `version`, `seq` and `updated_at` do not change and nothing
  is broadcast, so no device downloads the file again.

  `convert/2`, in order:

    1. reads the format 1 object, opens it, and checks its size and hash
       against the row;
    2. records both object keys (`attachment_reseals`) BEFORE the upload, so
       a crash leaves no object that nothing names;
    3. seals it as format 2 under a fresh key, stores it, reads it back and
       compares the digest;
    4. swaps the row, only if it is still the exact row read in step 1.
       Under the path lock every upload takes, and the rotation gate.

  An edit, a move out of the way, a delete or a key rotation in between makes
  the swap match nothing: the new object is deleted and the row is untouched.
  Anything that does not check out is skipped, never repaired here.

  The old object is kept for #{30} days, and `revert/1` puts a file back while
  it is there. `sweep/1` deletes it after that, or as soon as putting back is
  impossible or unwanted: the attachment moved on to another object, its row
  is gone, or the user's DEK was rotated (the old object is sealed under the
  retired key, which must not outlive the rotation).

  Keys and names never reach a log line.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Attachments.{Attachment, Format, ResealRecord, SegmentedCipher}
  alias Engram.Backfill.IdWindows
  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Vaults.Vault

  require Logger

  @keep_days 30
  # A record without a swap this old belongs to a run that died.
  @stale_s 3600

  @type skip ::
          :gone
          | :changed
          | :blob_missing
          | :decrypt_failed
          | :size_mismatch
          | :hash_mismatch
          | :read_back_failed
          | :no_old_copy
          | :rotation_in_progress
          | :no_key
          | :storage

  @doc "Days the format 1 object is kept after the swap."
  def keep_days, do: @keep_days

  @doc """
  The live format 1 attachments among `ids`, in a live vault of a live user,
  as `{id, user_id}`. `scope` `:admins` keeps only admin users' files. `ctx`
  is `IdWindows`' window context; runs outside any transaction.
  """
  @spec candidates([Ecto.UUID.t()], IdWindows.ctx(), :admins | :all) ::
          [{Ecto.UUID.t(), Ecto.UUID.t()}]
  def candidates(ids, ctx, scope) do
    query =
      from(a in Format.whole_rows(Attachment),
        join: v in Vault,
        on: v.id == a.vault_id and is_nil(v.deleted_at),
        join: u in User,
        on: u.id == a.user_id and is_nil(u.deleted_at),
        where: a.id in ^ids and is_nil(a.deleted_at) and a.verified == true,
        order_by: a.id,
        select: {a.id, a.user_id}
      )

    query = if scope == :admins, do: where(query, [_a, _v, u], u.role == "admin"), else: query
    read(ctx, query)
  end

  @doc "The swapped records among `ids` (records' own ids), as `{id, user_id}`."
  @spec revertible([Ecto.UUID.t()], IdWindows.ctx()) :: [{Ecto.UUID.t(), Ecto.UUID.t()}]
  def revertible(ids, ctx) do
    read(
      ctx,
      from(r in ResealRecord,
        where: r.id in ^ids and not is_nil(r.swapped_at),
        order_by: r.id,
        select: {r.id, r.user_id}
      )
    )
  end

  defp read(%{user_id: nil, repo: repo}, query), do: Repo.cross_tenant(fn -> repo.all(query) end)
  defp read(%{user_id: uid}, query), do: Repo.with_tenant!(uid, fn -> Repo.all(query) end)

  # -- Format 1 to format 2 ----------------------------------------------------

  @spec convert(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | {:skip, skip()}
  def convert(att_id, user_id) do
    gated(fn ->
      with {:ok, user} <- user(user_id),
           {:ok, att} <- whole_row(user_id, att_id),
           {:ok, plaintext} <- open(user, att),
           digest = SegmentedCipher.plaintext_digest([plaintext]),
           :ok <- same_content(user, att, plaintext, digest),
           :ok <- drop_unswapped(user_id, att_id) do
        reseal(user, att, plaintext, digest)
      end
    end)
  end

  defp whole_row(user_id, id) do
    row =
      Repo.with_tenant!(user_id, fn ->
        Repo.one(
          from(a in Format.whole_rows(Attachment),
            where:
              a.id == ^id and a.user_id == ^user_id and is_nil(a.deleted_at) and
                is_nil(a.dek_version_pending) and not is_nil(a.storage_key)
          )
        )
      end)

    if row, do: {:ok, row}, else: {:skip, :gone}
  end

  # Not `Attachments.load_content/2`: its missing-blob line pages, and a file
  # already lost before this ran is counted, not an incident.
  defp open(user, att) do
    case Storage.adapter().get(att.storage_key) do
      {:ok, sealed} ->
        case Attachments.open_whole(att, sealed, user) do
          {:ok, %{content: plaintext}} -> {:ok, plaintext}
          {:error, :decrypt_failed} -> {:skip, :decrypt_failed}
        end

      {:error, :not_found} ->
        {:skip, :blob_missing}

      {:error, _} ->
        {:skip, :storage}
    end
  end

  defp same_content(user, att, plaintext, digest) do
    case Crypto.dek_content_hash_key(user) do
      {:ok, key} ->
        cond do
          byte_size(plaintext) != att.size_bytes ->
            {:skip, :size_mismatch}

          expected_hash(att, key, plaintext, digest) != att.content_hash ->
            {:skip, :hash_mismatch}

          true ->
            :ok
        end

      _ ->
        {:skip, :no_key}
    end
  end

  defp expected_hash(%{content_hash_version: 2}, key, _plaintext, digest),
    do: Attachments.content_hash(key, digest)

  defp expected_hash(_att, key, plaintext, _digest),
    do: Crypto.hmac_content_hash(key, plaintext)

  defp reseal(user, att, plaintext, digest) do
    record = record!(user, att)

    case store(att, plaintext, digest, record) do
      {:ok, columns, file_key} ->
        case swap(user, att, record, columns, file_key) do
          :ok -> :ok
          {:skip, _} = skip -> drop(record, skip)
        end

      {:skip, _} = skip ->
        drop(record, skip)
    end
  rescue
    # The gate raises from inside a tenant transaction, after the upload.
    e ->
      RotationGate.ungated(fn -> drop_unswapped(user.id, att.id) end)
      reraise e, __STACKTRACE__
  end

  defp record!(user, att) do
    Repo.with_tenant!(user.id, fn ->
      Repo.insert!(%ResealRecord{
        user_id: user.id,
        vault_id: att.vault_id,
        attachment_id: att.id,
        old_key: att.storage_key,
        old_nonce: att.content_nonce,
        old_version_id: att.storage_version_id,
        old_key_fp: att.storage_key_fp,
        new_key: Storage.object_key(user.id, att.vault_id, Ecto.UUID.generate()),
        dek_version: user.dek_version
      })
    end)
  end

  defp store(att, plaintext, digest, record) do
    file_key = SegmentedCipher.new_file_key()
    upload_id = Ecto.UUID.generate()

    with {:ok, part_size, count, sealed} <-
           SegmentedCipher.seal_object(plaintext, file_key, upload_id),
         {:ok, version} <-
           record.new_key
           |> Storage.adapter().put(sealed, content_type: att.mime_type)
           |> Storage.written_version(),
         columns = %{
           upload_id: upload_id,
           segment_size: part_size,
           segment_count: count,
           storage_key: record.new_key,
           storage_version_id: version,
           storage_key_fp: Attachments.key_fp(record.new_key)
         },
         {:ok, ^digest} <- read_back(att, columns, file_key) do
      {:ok, columns, file_key}
    else
      {:error, {:storage, _}} -> {:skip, :storage}
      {:error, reason} when reason != :segment_corrupt -> {:skip, :storage}
      # Too large, a corrupt segment, or another digest.
      _ -> {:skip, :read_back_failed}
    end
  end

  defp read_back(att, columns, file_key) do
    att
    |> Map.merge(columns)
    |> Map.put(:encryption_version, 2)
    |> Format.stored_object()
    |> Attachments.read_back_digest(file_key, exact: true)
  end

  # Compare-and-swap on the object, nonce and format read in step 1. The path
  # lock orders it against an upload to the same path, which reads the row,
  # writes it and then deletes the object it read.
  defp swap(user, att, record, columns, file_key) do
    {:ok, dek} = Crypto.get_dek(user)
    {wrapped, nonce} = SegmentedCipher.wrap_key(file_key, dek, att.id)
    fields = Map.merge(columns, %{wrapped_file_key: wrapped, file_key_nonce: nonce})

    # Not `dek_version`: it also says how the row's path is sealed.
    set =
      2
      |> Format.row_attrs(fields, user, %{id: att.vault_id})
      |> Map.drop([:user_id, :vault_id, :deleted_at, :dek_version])
      |> Map.to_list()

    locked(user, att.path_hmac, record.dek_version, fn ->
      {n, _} =
        Repo.update_all(
          from(a in Format.whole_rows(Attachment),
            where:
              a.id == ^att.id and a.user_id == ^user.id and a.storage_key == ^att.storage_key and
                a.content_nonce == ^att.content_nonce and is_nil(a.deleted_at) and
                is_nil(a.dek_version_pending)
          ),
          set: set
        )

      if n == 1, do: mark(record, DateTime.utc_now(:second)), else: {:error, :changed}
    end)
  end

  # -- Back to format 1 --------------------------------------------------------

  @doc """
  Puts one re-sealed attachment (by record id) back on its format 1 object,
  after opening that object. Skips a file that has moved on since.
  """
  @spec revert(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | {:skip, skip()}
  def revert(record_id, user_id) do
    gated(fn ->
      with {:ok, user} <- user(user_id),
           {:ok, record, att} <- swapped(user_id, record_id),
           :ok <- if(record.dek_version == user.dek_version, do: :ok, else: {:skip, :no_old_copy}),
           old = old_row(att, record),
           {:ok, plaintext} <- open(user, old),
           digest = SegmentedCipher.plaintext_digest([plaintext]),
           :ok <- same_content(user, old, plaintext, digest),
           :ok <- put_back(user, att, record) do
        drop(record, :ok)
      end
    end)
  end

  defp swapped(user_id, record_id) do
    found =
      Repo.with_tenant!(user_id, fn ->
        Repo.one(
          from(r in ResealRecord,
            join: a in Attachment,
            on: a.id == r.attachment_id and a.storage_key == r.new_key,
            where: r.id == ^record_id and not is_nil(r.swapped_at),
            select: {r, a}
          )
        )
      end)

    case found do
      {record, att} -> {:ok, record, att}
      nil -> {:skip, :gone}
    end
  end

  defp old_columns(record) do
    record.old_nonce
    |> Format.whole_columns()
    |> Keyword.merge(
      storage_key: record.old_key,
      storage_version_id: record.old_version_id,
      storage_key_fp: record.old_key_fp
    )
  end

  defp old_row(att, record), do: struct!(att, old_columns(record))

  defp put_back(user, att, record) do
    locked(user, att.path_hmac, record.dek_version, fn ->
      {n, _} =
        Repo.update_all(
          from(a in Attachment,
            where:
              a.id == ^att.id and a.user_id == ^user.id and a.storage_key == ^record.new_key and
                is_nil(a.dek_version_pending)
          ),
          set: old_columns(record)
        )

      if n == 1, do: mark(record, nil), else: {:error, :changed}
    end)
  end

  # -- Shared ------------------------------------------------------------------

  defp gated(fun) do
    case RotationGate.run(fun) do
      {:error, :rotation_in_progress} -> {:skip, :rotation_in_progress}
      result -> result
    end
  end

  defp user(user_id) do
    with %User{deleted_at: nil} = user <- Accounts.get_user_uncached(user_id),
         :ok <- Attachments.rotation_gate(user, user.dek_version) do
      {:ok, user}
    else
      {:error, :rotation_in_progress} -> {:skip, :rotation_in_progress}
      _ -> {:skip, :gone}
    end
  end

  # Lock order as `Attachments.commit_row/8`: path, then the users row.
  defp locked(user, path_hmac, dek_version, fun) do
    result =
      Repo.transaction(fn ->
        :ok = Attachments.acquire_path_lock(user.id, path_hmac)

        with :ok <- Attachments.rotation_gate(user, dek_version),
             :ok <- Repo.with_tenant!(user.id, fun) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, _} -> :ok
      {:error, reason} -> {:skip, reason}
    end
  end

  defp mark(record, at) do
    {1, _} =
      Repo.update_all(from(r in ResealRecord, where: r.id == ^record.id), set: [swapped_at: at])

    :ok
  end

  # The format 2 object of a record whose attachment does not point at it,
  # then the record. A failed delete keeps the record for the sweep.
  defp drop(record, result) do
    _ = RotationGate.ungated(fn -> drop_unswapped(record.user_id, record.attachment_id) end)
    result
  end

  # Only a record without a swap: a swap that did commit is never undone here.
  defp drop_unswapped(user_id, att_id) do
    record =
      Repo.with_tenant!(user_id, fn ->
        Repo.one(from(r in ResealRecord, where: r.attachment_id == ^att_id))
      end)

    case record do
      nil -> :ok
      %{swapped_at: nil} -> delete_object(record, record.new_key)
      # An earlier re-seal of a file that is format 1 again (a restored
      # version, a put back that stopped half way): its old object is the
      # sweep's to delete, once nothing points at it.
      _ -> {:skip, :changed}
    end
  end

  defp delete_object(record, key) do
    case Storage.adapter().delete(key) do
      :ok ->
        Repo.with_tenant!(record.user_id, fn ->
          Repo.delete_all(from(r in ResealRecord, where: r.id == ^record.id))
        end)

        :ok

      {:error, _} ->
        {:skip, :storage}
    end
  end

  # -- Sweep -------------------------------------------------------------------

  @doc """
  Deletes what re-seals left behind (see the moduledoc) and the records that
  named it. Walks the records in id windows; an object any attachment row
  still points at is never deleted.
  """
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now) do
    {:ok, {deleted, failed}} =
      IdWindows.reduce_all(
        ResealRecord,
        {0, 0},
        fn ids, ctx, {deleted, failed} ->
          {d, f} = sweep_window(ids, ctx, now)
          {:cont, {deleted + d, failed + f}}
        end,
        batch_size: 500,
        fun_in_tenant: false
      )

    if deleted + failed > 0 do
      Logger.info(
        "attachment reseal sweep",
        Metadata.with_category(:info, :oban, total_count: deleted, left: failed)
      )
    end

    :ok
  end

  defp sweep_window(ids, ctx, now) do
    kept_until = DateTime.add(now, -@keep_days, :day)
    stale = DateTime.add(now, -@stale_s, :second)

    due =
      read(
        ctx,
        from(r in ResealRecord,
          left_join: a in Attachment,
          on: a.id == r.attachment_id,
          join: u in User,
          on: u.id == r.user_id,
          where: r.id in ^ids,
          where:
            (is_nil(r.swapped_at) and r.inserted_at < ^stale) or
              (not is_nil(r.swapped_at) and
                 (r.swapped_at < ^kept_until or is_nil(a.id) or is_nil(a.storage_key) or
                    a.storage_key != r.new_key or u.dek_version != r.dek_version)),
          select: %{
            id: r.id,
            user_id: r.user_id,
            key:
              fragment(
                "CASE WHEN ? IS NULL THEN ? ELSE ? END",
                r.swapped_at,
                r.new_key,
                r.old_key
              )
          }
        )
      )

    if due == [], do: {0, 0}, else: delete_due(due, ctx)
  end

  defp delete_due(due, ctx) do
    keys = Enum.map(due, & &1.key)
    users = due |> Enum.map(& &1.user_id) |> Enum.uniq()

    used =
      ctx
      |> read(
        from(a in Attachment,
          where: a.user_id in ^users and a.storage_key in ^keys,
          select: a.storage_key
        )
      )
      |> MapSet.new()

    {free, held} = Enum.split_with(due, &(&1.key not in used))
    {gone, failed} = Storage.delete_keys(Enum.map(free, & &1.key))

    # A record whose object is in use says nothing true any more: drop it,
    # keep the object.
    spent = for r <- free, r.key in gone, do: r.id
    ids = spent ++ Enum.map(held, & &1.id)
    query = from(r in ResealRecord, where: r.id in ^ids)

    case ctx do
      %{user_id: nil, repo: repo} -> Repo.cross_tenant(fn -> repo.delete_all(query) end)
      %{user_id: uid} -> Repo.with_tenant!(uid, fn -> Repo.delete_all(query) end)
    end

    {length(spent), length(failed)}
  end
end
