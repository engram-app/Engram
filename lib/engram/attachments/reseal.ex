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
       a crash leaves no object that nothing names. One record per attachment:
       a second run on the same file finds it and skips;
    3. seals it as format 2 under a fresh key, stores it, reads it back and
       compares the digest;
    4. swaps the row, only if it is still the exact row read in step 1.
       Under the path lock every upload takes, and the rotation gate.

  An edit, a rename, a delete or a key rotation in between makes the swap
  match nothing: the new object is deleted and the row is untouched. Anything
  that does not check out is skipped, never repaired here. An upload that was
  already waiting to replace the file still replaces it
  (`Uploads.move_seal_base/4`).

  The old object is kept for #{30} days, and `revert/1` puts a file back while
  it is there. `sweep/1` deletes it after that, or as soon as putting back is
  impossible or unwanted: the attachment moved on to another object, its row
  is gone, or the user's DEK was rotated (the old object is sealed under the
  retired key, which must not outlive the rotation).

  ## Who may delete an object

  Only whoever claimed the record: `dropping_at`, set in one UPDATE that
  repeats the state it was decided on (swapped or not). `mark/2`, in the
  swap's and the put back's own transaction, needs an unclaimed record, and
  the two UPDATEs wait for each other on the record's row. So either the row
  moved and nothing is deleted, or the claim stands and the row does not
  move. The claim holder then deletes only what no attachment points at.

  Keys and names never reach a log line.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Attachments.{Attachment, Format, ResealRecord, SegmentedCipher, Uploads}
  alias Engram.Backfill.IdWindows
  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Vaults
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
          | :in_progress
          | :rotation_in_progress
          | :no_key
          | :storage

  @doc "Days the format 1 object is kept after the swap."
  def keep_days, do: @keep_days

  @doc """
  The live format 1 attachments among `ids`, in a live vault of a live user,
  as `{id, user_id}`. `scope` `:admins` keeps only the files of
  `User.staff_roles/0`. `ctx` is `IdWindows`' window context; runs outside any transaction.
  """
  @spec candidates([Ecto.UUID.t()], IdWindows.ctx(), :admins | :all) ::
          [{Ecto.UUID.t(), Ecto.UUID.t()}]
  def candidates(ids, ctx, scope) do
    query =
      from(a in Format.live_whole_rows(),
        join: v in Vault,
        on: v.id == a.vault_id and is_nil(v.deleted_at),
        join: u in User,
        on: u.id == a.user_id and is_nil(u.deleted_at),
        where: a.id in ^ids and a.verified == true,
        order_by: a.id,
        select: {a.id, a.user_id}
      )

    query =
      if scope == :admins,
        do: where(query, [_a, _v, u], u.role in ^User.staff_roles()),
        else: query

    read(ctx, query)
  end

  @doc "The swapped records among `ids` (records' own ids), as `{id, user_id}`."
  @spec revertible([Ecto.UUID.t()], IdWindows.ctx()) :: [{Ecto.UUID.t(), Ecto.UUID.t()}]
  def revertible(ids, ctx) do
    read(
      ctx,
      from(r in ResealRecord,
        where: r.id in ^ids and not is_nil(r.swapped_at) and is_nil(r.dropping_at),
        order_by: r.id,
        select: {r.id, r.user_id}
      )
    )
  end

  defp read(ctx, query), do: in_ctx(ctx, & &1.all(query))

  # -- Format 1 to format 2 ----------------------------------------------------

  @spec convert(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | {:skip, skip()}
  def convert(att_id, user_id) do
    gated(fn ->
      with {:ok, user} <- user(user_id),
           {:ok, att} <- whole_row(user_id, att_id),
           {:ok, plaintext} <- open(user, att),
           digest = SegmentedCipher.plaintext_digest([plaintext]),
           :ok <- same_content(user, att, plaintext, digest),
           {:ok, record} <- record(user, att) do
        reseal(user, att, record, plaintext, digest)
      end
    end)
  end

  defp whole_row(user_id, id) do
    row =
      Repo.with_tenant!(user_id, fn ->
        Repo.one(
          from(a in Format.live_whole_rows(),
            where:
              a.id == ^id and a.user_id == ^user_id and is_nil(a.dek_version_pending) and
                not is_nil(a.storage_key)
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
          {:error, _key_reason} -> {:skip, :no_key}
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

  defp reseal(user, att, record, plaintext, digest) do
    with {:ok, columns, file_key} <- store(att, plaintext, digest, record),
         :ok <- swap(user, att, record, columns, file_key) do
      :ok
    else
      {:skip, _} = skip ->
        :ok = discard_new(record)
        skip
    end
  rescue
    # The gate raises from inside a tenant transaction, after the upload.
    e ->
      _ = RotationGate.ungated(fn -> discard_new(record) end)
      reraise e, __STACKTRACE__
  end

  # The record is also the lock: a second run on this file, or one that died
  # and is not swept yet, already holds the attachment's one record.
  defp record(user, att) do
    record = %ResealRecord{
      id: Ecto.UUID.generate(),
      user_id: user.id,
      vault_id: att.vault_id,
      attachment_id: att.id,
      old_key: att.storage_key,
      old_nonce: att.content_nonce,
      old_version_id: att.storage_version_id,
      old_key_fp: att.storage_key_fp,
      new_key: Storage.object_key(user.id, att.vault_id, Ecto.UUID.generate()),
      dek_version: user.dek_version
    }

    row =
      record
      |> Map.take(ResealRecord.__schema__(:fields) -- [:inserted_at, :swapped_at, :dropping_at])
      |> Map.to_list()

    {n, _} =
      Repo.with_tenant!(user.id, fn ->
        Repo.insert_all(ResealRecord, [row],
          on_conflict: :nothing,
          conflict_target: [:attachment_id]
        )
      end)

    if n == 1, do: {:ok, record}, else: {:skip, :in_progress}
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

    move(user, att, record, DateTime.utc_now(:second), fn ->
      from(a in Format.live_whole_rows(), where: a.content_nonce == ^att.content_nonce)
      |> update(set: ^set)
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
           :ok <-
             move(user, att, record, nil, fn ->
               update(Attachment, set: ^old_columns(record))
             end) do
        discard_new(record)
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
            where: r.id == ^record_id and not is_nil(r.swapped_at) and is_nil(r.dropping_at),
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

  # The one write that moves a row between its two objects, both ways:
  # `att` is the row as read, `swapped_at` what the record says after it.
  # Matches only a row still on that object at that path: the lock is on the
  # path as read, so a renamed file is left for the next walk.
  #
  # Lock order as `Attachments.commit_row/8`: path, vault, then the users row
  # (an account delete takes the vaults before the users row, #2339).
  defp move(user, att, record, swapped_at, update) do
    to = if swapped_at, do: record.new_key, else: record.old_key

    result =
      Repo.transaction(fn ->
        :ok = Attachments.acquire_path_lock(user.id, att.path_hmac)

        with :ok <- Repo.with_tenant!(user.id, fn -> Vaults.lock_seq(att.vault_id) end),
             :ok <- Attachments.rotation_gate(user, record.dek_version),
             :ok <-
               Repo.with_tenant!(user.id, fn ->
                 query =
                   where(
                     update.(),
                     [a],
                     a.id == ^att.id and a.user_id == ^user.id and
                       a.storage_key == ^att.storage_key and a.path_hmac == ^att.path_hmac and
                       is_nil(a.dek_version_pending)
                   )

                 with {1, _} <- Repo.update_all(query, []),
                      :ok <- mark(record, swapped_at) do
                   Uploads.move_seal_base(user.id, att.id, att.storage_key, to)
                 else
                   _ -> {:error, :changed}
                 end
               end) do
          :ok
        else
          :none -> Repo.rollback(:gone)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, _} -> :ok
      {:error, reason} -> {:skip, reason}
    end
  end

  # Refused once the record is claimed for deletion.
  defp mark(record, at) do
    query = from(r in ResealRecord, where: r.id == ^record.id and is_nil(r.dropping_at))

    case Repo.update_all(query, set: [swapped_at: at]) do
      {1, _} -> :ok
      {0, _} -> {:error, :changed}
    end
  end

  # This run's format 2 object, when the row does not point at it, and its
  # record. Whatever fails here is the sweep's.
  defp discard_new(%{user_id: user_id, id: id}) do
    ctx = %{user_id: user_id, repo: Repo}
    _ = ctx |> claim([], [id]) |> delete_claimed(ctx)
    :ok
  end

  # -- Sweep -------------------------------------------------------------------

  @doc """
  Deletes what re-seals left behind (see the moduledoc) and the records that
  named it. Walks the records in id windows; an object any attachment row
  still points at is never deleted. While `undo?`, no old object expires by
  age: the undo needs it.
  """
  @spec sweep(DateTime.t(), boolean()) :: :ok
  def sweep(now, undo? \\ false) do
    {:ok, {deleted, failed}} =
      IdWindows.reduce_all(
        ResealRecord,
        {0, 0},
        fn ids, ctx, {deleted, failed} ->
          {swapped, unswapped} = due(ids, ctx, now, undo?)
          {d, f} = ctx |> claim(swapped, unswapped) |> delete_claimed(ctx)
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

  # The ids to claim, split by the state that makes them due. None of these
  # reasons can stop being true while the record stays in that state.
  defp due(ids, ctx, now, undo?) do
    # While undoing, nothing is older than this.
    kept_until =
      if undo?, do: ~U[1970-01-01 00:00:00Z], else: DateTime.add(now, -@keep_days, :day)

    stale = DateTime.add(now, -@stale_s, :second)

    rows =
      read(
        ctx,
        from(r in ResealRecord,
          left_join: a in Attachment,
          on: a.id == r.attachment_id,
          join: u in User,
          on: u.id == r.user_id,
          where: r.id in ^ids,
          where:
            not is_nil(r.dropping_at) or
              (is_nil(r.swapped_at) and r.inserted_at < ^stale) or
              (not is_nil(r.swapped_at) and
                 (r.swapped_at < ^kept_until or is_nil(a.id) or is_nil(a.storage_key) or
                    a.storage_key != r.new_key or u.dek_version != r.dek_version)),
          select: {r.id, not is_nil(r.swapped_at)}
        )
      )

    {swapped, unswapped} = Enum.split_with(rows, &elem(&1, 1))
    {Enum.map(swapped, &elem(&1, 0)), Enum.map(unswapped, &elem(&1, 0))}
  end

  # The records claimed, committed before anything is deleted. One that was
  # swapped or put back since it was read no longer matches.
  defp claim(_ctx, [], []), do: []

  defp claim(ctx, swapped, unswapped) do
    query =
      from(r in ResealRecord,
        where:
          (r.id in ^swapped and not is_nil(r.swapped_at)) or
            (r.id in ^unswapped and is_nil(r.swapped_at)),
        select: map(r, [:id, :user_id, :old_key, :new_key, :swapped_at])
      )

    {_n, claimed} =
      in_ctx(ctx, fn repo ->
        repo.update_all(query, set: [dropping_at: DateTime.utc_now(:second)])
      end)

    claimed
  end

  defp delete_claimed([], _ctx), do: {0, 0}

  defp delete_claimed(claimed, ctx) do
    # Unswapped: only the object that was never used. Swapped: either, since
    # a file that moved on may have left both behind.
    by_record =
      Map.new(claimed, fn r ->
        {r.id, if(r.swapped_at, do: [r.old_key, r.new_key], else: [r.new_key])}
      end)

    keys = by_record |> Map.values() |> List.flatten()
    users = claimed |> Enum.map(& &1.user_id) |> Enum.uniq()

    used =
      read(
        ctx,
        from(a in Attachment,
          where: a.user_id in ^users and a.storage_key in ^keys,
          select: a.storage_key
        )
      )

    {_gone, failures} = Storage.delete_keys(keys -- used)
    failed = Enum.map(failures, &elem(&1, 0))

    # A record goes once nothing it names is left to delete.
    done = for {id, named} <- by_record, not Enum.any?(named, &(&1 in failed)), do: id

    {n, _} =
      in_ctx(ctx, fn repo ->
        repo.delete_all(from(r in ResealRecord, where: r.id in ^done))
      end)

    {n, map_size(by_record) - n}
  end

  defp in_ctx(%{user_id: nil, repo: repo}, fun), do: Repo.cross_tenant(fn -> fun.(repo) end)
  defp in_ctx(%{user_id: uid}, fun), do: Repo.with_tenant!(uid, fn -> fun.(Repo) end)
end
