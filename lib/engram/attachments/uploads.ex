defmodule Engram.Attachments.Uploads do
  @moduledoc """
  Chunked (multipart) attachment uploads: start a session, PUT parts in any
  order (a re-PUT replaces the part), then complete into a live attachment in
  content format v2 (`Engram.Attachments.SegmentedCipher`).

  Each part is sealed as one segment under a per-file key before it reaches
  storage, so no plaintext is ever stored. `start/3` counts the user's open
  sessions against the quota at their declared sizes; `complete/3` re-checks
  it against live usage under the same per-path lock single-request uploads
  take (`Attachments.commit_row/8`).

  The blob key is per upload (`Storage.object_key/3` on the upload id), never
  shared with the row it replaces, so a refused or abandoned upload can be
  dropped without touching the live blob.
  """

  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Format
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.RotationGate
  alias Engram.Links
  alias Engram.Logger.Metadata
  alias Engram.Notes.PathSanitizer
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Storage.MimeWhitelist

  require Logger

  # Part size and the part-count ceiling (S3's 10,000, which bounds files when
  # max_file_bytes is unlimited, the self-host default) are the part-size rule
  # in native/engram_core/src/segment.rs, through SegmentedCipher.

  # Open (not completed) sessions one user may hold. Each holds its parts in
  # storage before complete counts them, and a re-PUT keeps it from expiring.
  @max_open_sessions 4

  @doc "The part size new uploads use, advertised to clients."
  @spec part_size() :: pos_integer()
  def part_size, do: SegmentedCipher.part_size()

  @doc "Composable tenant scope for upload sessions (see `Attachments.scoped/2`)."
  @spec scoped(map(), map() | term()) :: Ecto.Query.t()
  def scoped(user, %{id: vault_id}), do: scoped(user, vault_id)

  def scoped(user, vault_id),
    do: from(u in Upload, where: u.user_id == ^user.id and u.vault_id == ^vault_id)

  @request_types %{path: :string, size_bytes: :integer, mtime: :float, mime_type: :string}

  @doc """
  Opens an upload session for a file of `size_bytes`. Refuses up front what
  `complete/3` would refuse, so a client never sends parts for nothing.

  The user's other open sessions count against the quota at their declared
  sizes, and at most #{@max_open_sessions} may be open at once
  (`:too_many_uploads`), checked again under the per-user quota lock at the
  insert. A file over 10,000 parts is `{:too_large, max}` on every plan.
  """
  @spec start(map(), map(), map()) ::
          {:ok, Upload.t()}
          | {:error,
             {:extension_not_allowed, String.t()}
             | :invalid_mime
             | :invalid_path
             | {:too_large, integer()}
             | {:storage_cap_reached, integer(), integer()}
             | :too_many_uploads
             | :multipart_unsupported
             | :rotation_in_progress
             | {:storage, term()}
             | Ecto.Changeset.t()}
  def start(user, vault, attrs) do
    with :ok <- Attachments.rotation_gate(user),
         {:ok, req} <- cast_request(attrs),
         path = PathSanitizer.sanitize(req.path),
         :ok <- PathSanitizer.check(path),
         mime = req[:mime_type] || MimeWhitelist.detect_mime(path),
         :ok <- MimeWhitelist.check(mime, path),
         :ok <- Attachments.validate_size(req.size_bytes, user),
         {:ok, part_size, part_count} <- layout(req.size_bytes),
         true <- Storage.adapter().multipart?() || {:error, :multipart_unsupported},
         {:ok, user} <- Crypto.ensure_user_dek(user),
         # Before any key is derived; re-checked at the insert.
         dek_version = RotationGate.dek_version(user.id),
         {:ok, filter_key} <- Crypto.dek_filter_key(user),
         {:ok, dek} <- Crypto.get_dek(user),
         path_hmac = Crypto.hmac_field(filter_key, path),
         :ok <- Attachments.settle(user, vault, [path]),
         existing = Attachments.fetch_existing(user, vault.id, path_hmac),
         # Early refusal before the multipart starts; authoritative under the
         # lock at the insert.
         :ok <- check_capacity(user, existing, req.size_bytes) do
      id = Ecto.UUID.generate()
      att_id = if existing, do: existing.id, else: Ecto.UUID.generate()
      {wrapped, key_nonce} = SegmentedCipher.wrap_key(SegmentedCipher.new_file_key(), dek, att_id)
      {path_ct, path_n} = Envelope.encrypt(path, dek, path_aad(id))
      storage_key = Storage.object_key(user.id, vault.id, id)

      with {:ok, s3_upload_id} <- start_multipart(storage_key) do
        aborting_on_failure(storage_key, s3_upload_id, fn ->
          %Upload{id: id}
          |> Upload.changeset(%{
            user_id: user.id,
            vault_id: vault.id,
            attachment_id: att_id,
            path_hmac: path_hmac,
            path_ciphertext: path_ct,
            path_nonce: path_n,
            mime_type: mime,
            size_bytes: req.size_bytes,
            mtime: req[:mtime],
            part_size: part_size,
            part_count: part_count,
            storage_key: storage_key,
            s3_upload_id: s3_upload_id,
            wrapped_file_key: wrapped,
            file_key_nonce: key_nonce,
            dek_version: dek_version
          })
          |> insert_session(user, existing, dek_version)
        end)
      end
    end
  end

  @doc """
  Takes the per-user upload start lock in the caller's transaction. Every
  session start (chunked and direct) takes this one key, so two starts of
  either kind cannot both pass the shared open-session and quota check. Its
  own key, not the quota lock: a start need not wait on a complete, whose
  commit moves a session's bytes from open to live in one transaction
  (counted either way).
  """
  @spec lock_starts!(map()) :: :ok
  def lock_starts!(user), do: Repo.advisory_lock!("attachment_upload_start:" <> user.id)

  # Gated again inside the insert's transaction (share-locks the user row): a
  # session committed after rotation swept the sessions would keep a file key
  # and path under the retiring DEK.
  defp insert_session(changeset, user, existing, dek_version) do
    Repo.with_tenant(user.id, fn ->
      :ok = lock_starts!(user)

      with :ok <- Attachments.rotation_gate(user, dek_version),
           :ok <-
             check_capacity(user, existing, Ecto.Changeset.get_field(changeset, :size_bytes)),
           do: Repo.insert(changeset)
    end)
    |> unwrap()
  end

  # Runs `insert` (the session row write) and aborts the multipart upload it
  # was opened for on any refusal or raise, so storage never keeps an upload
  # no session row points at.
  defp aborting_on_failure(storage_key, s3_upload_id, insert) do
    case insert.() do
      {:ok, upload} ->
        {:ok, upload}

      {:error, _} = err ->
        # Best-effort; abort_storage logs its own failure.
        _ = abort_storage(storage_key, s3_upload_id)
        err
    end
  rescue
    e ->
      _ = abort_storage(storage_key, s3_upload_id)
      reraise e, __STACKTRACE__
  end

  defp layout(size) do
    with :error <- SegmentedCipher.layout(size),
         do: {:error, {:too_large, SegmentedCipher.max_size()}}
  end

  # The quota with the user's open sessions counted at their declared sizes,
  # and the open-session cap. `existing` is the live row at the path, whose
  # size the write replaces (as for any upload). The cap counts server-route
  # sessions only: client-sealed (`direct`) sessions have their own cap, so
  # an open direct batch never makes this route answer `too_many_uploads`
  # (spec 2026-12-09 section 5). The pending bytes span both.
  defp check_capacity(user, existing, size) do
    %{server: count, pending_bytes: pending} = open_sessions(user)

    if count >= @max_open_sessions,
      do: {:error, :too_many_uploads},
      else: Attachments.validate_storage_cap(user, existing, size + pending)
  end

  @doc """
  The user's open (not completed) sessions: how many of each kind (server
  route and client-sealed `direct`, which have separate caps) and the bytes
  they declared, which count against the quota whatever the kind.

  `v3_hour: true` adds `v3_hour_bytes`, the plaintext bytes of the format 3
  sessions the user started in the last hour, completed or not (the hourly
  v3 budget, spec 2026-12-16 section 6). Same statement, its own term
  (served by `attachment_uploads_v3_budget`): the sum is SQL, so it is
  cluster-wide, and under `lock_starts!/1` it is exact.
  """
  @spec open_sessions(map(), keyword()) :: %{
          required(:server) => non_neg_integer(),
          required(:direct) => non_neg_integer(),
          required(:pending_bytes) => non_neg_integer(),
          optional(:v3_hour_bytes) => non_neg_integer()
        }
  def open_sessions(user, opts \\ []) do
    {:ok, result} =
      Repo.with_tenant(user.id, fn -> Repo.one(open_query(user, opts[:v3_hour])) end)

    case result do
      {server, direct, pending} ->
        %{server: server, direct: direct, pending_bytes: pending}

      {server, direct, pending, v3_hour} ->
        %{server: server, direct: direct, pending_bytes: pending, v3_hour_bytes: v3_hour}
    end
  end

  defp open_query(user, true) do
    from(u in open_rows(user),
      select:
        {filter(count(u.id), not u.direct), filter(count(u.id), u.direct),
         type(coalesce(sum(u.size_bytes), 0), :integer),
         type(
           fragment(
             "(SELECT coalesce(sum(h.size_bytes), 0) FROM attachment_uploads h WHERE h.user_id = ? AND h.format = 3 AND h.inserted_at > now() - interval '1 hour')",
             type(^user.id, Ecto.UUID)
           ),
           :integer
         )}
    )
  end

  defp open_query(user, _v3_hour) do
    from(u in open_rows(user),
      select:
        {filter(count(u.id), not u.direct), filter(count(u.id), u.direct),
         type(coalesce(sum(u.size_bytes), 0), :integer)}
    )
  end

  defp open_rows(user),
    do: from(u in Upload, where: u.user_id == ^user.id and is_nil(u.completed_at))

  @doc """
  Seals and stores part `n` (1-based). Its size must be exactly `part_size`,
  or the remainder for the final part; both are checked before any storage
  call. Re-sending a part replaces it.
  """
  @spec put_part(map(), map(), Ecto.UUID.t(), integer(), binary()) ::
          {:ok, %{part: pos_integer()}}
          | {:error,
             :not_found
             | :upload_completed
             | :bad_part_number
             | :bad_part_size
             | :rotation_in_progress
             | {:storage, term()}}
  def put_part(user, vault, upload_id, n, bytes) when is_binary(bytes) do
    user = Crypto.fresh_user(user)

    with :ok <- Attachments.rotation_gate(user),
         {:ok, up} <- fetch(user, vault, upload_id),
         :ok <- if(up.completed_at, do: {:error, :upload_completed}, else: :ok),
         :ok <- check_part(up, n, byte_size(bytes)),
         {:ok, file_key} <- file_key(user, up, up.attachment_id),
         sealed = SegmentedCipher.seal_segment(bytes, file_key, up.id, n - 1, up.part_count),
         {:ok, etag} <- upload_part(up, n, sealed) do
      # One atomic jsonb merge, so concurrent parts cannot lose each other.
      {count, _} =
        Repo.with_tenant(user.id, fn ->
          from(u in scoped(user, vault),
            where: u.id == ^up.id and is_nil(u.completed_at),
            update: [
              set: [
                parts:
                  fragment(
                    "? || jsonb_build_object(?::text, ?::text)",
                    u.parts,
                    ^Integer.to_string(n),
                    ^etag
                  ),
                updated_at: ^DateTime.utc_now(:second)
              ]
            ]
          )
          |> Repo.update_all([])
        end)
        |> unwrap()
        |> elem(1)

      if count == 1, do: {:ok, %{part: n}}, else: {:error, :not_found}
    end
  end

  @doc """
  Which parts the server holds, for a client resuming an upload, and whether
  complete already committed it (then complete again returns the attachment).
  """
  @spec status(map(), map(), Ecto.UUID.t()) ::
          {:ok,
           %{
             done: [pos_integer()],
             part_count: pos_integer(),
             part_size: pos_integer(),
             completed: boolean()
           }}
          | {:error, :not_found}
  def status(user, vault, upload_id) do
    with {:ok, up} <- fetch(user, vault, upload_id) do
      {:ok,
       %{
         done: done(up),
         part_count: up.part_count,
         part_size: up.part_size,
         completed: not is_nil(up.completed_at)
       }}
    end
  end

  @doc """
  Assembles the parts and commits the live attachment. Refused while parts are
  missing (the session stays resumable) or when the file no longer fits the
  quota (the session and its blob are dropped).

  Idempotent: the commit marks the session completed instead of deleting it,
  so a client whose first complete timed out after the commit gets the same
  attachment from a retry, or `:upload_superseded` once that attachment was
  deleted or overwritten since (done: the bytes were committed, a later write
  replaced them). `:not_found` is only ever a session that never committed.

  `opts[:base_hash]` is the compare-and-swap guard of
  `Attachments.commit_row/8`: a stale one refuses with `{:stale_base, live}`
  and keeps the session open, so a retry with the current hash completes it.
  """
  @spec complete(map(), map(), Ecto.UUID.t(), keyword()) ::
          {:ok, Attachment.t()}
          | {:error,
             :not_found
             | {:missing_parts, [pos_integer()]}
             | {:storage_cap_reached, integer(), integer()}
             | :rotation_in_progress
             | {:stale_base, Attachment.t()}
             | {:storage, term()}}
  def complete(user, vault, upload_id, opts \\ []) do
    user = Crypto.fresh_user(user)

    case fetch(user, vault, upload_id) do
      {:ok, %Upload{completed_at: %DateTime{}} = up} ->
        replayed(user, vault, up)

      {:ok, up} ->
        case complete_session(user, vault, up, opts) do
          # A rolled-back duplicate, or a read-back that lost the session blob
          # to a no-op complete: either way another caller may have finished it.
          {:error, :not_found} = err ->
            lost_race(user, vault, upload_id, err)

          {:error, {:storage, _}} = err ->
            lost_race(user, vault, upload_id, err)

          result ->
            result
        end

      err ->
        err
    end
  end

  # A concurrent complete committed the session while this one ran: answer
  # with that attachment. Otherwise this call's own error (:not_found when an
  # abort got there first).
  defp lost_race(user, vault, upload_id, err) do
    case fetch(user, vault, upload_id) do
      {:ok, %Upload{completed_at: %DateTime{}} = up} -> replayed(user, vault, up)
      _ -> err
    end
  end

  @doc """
  A completed session's answer to a replayed complete (either route): its
  committed row, or `:upload_superseded` once a later write replaced or
  deleted it. Unlike `:not_found` (no session, e.g. one a terminal refusal
  dropped), that one proves these bytes were committed, so the client counts
  it as done and never writes the file over the newer one.
  """
  @spec replayed(map(), map(), Upload.t()) :: {:ok, Attachment.t()} | {:error, term()}
  def replayed(user, vault, %Upload{completed_at: %DateTime{}} = up) do
    case committed(user, vault, up) do
      {:error, :not_found} -> {:error, :upload_superseded}
      other -> other
    end
  end

  # The attachment a completed session committed, read fresh: still live and
  # still holding this upload's blob (an overwrite moves it to a fresh key, a
  # move keeps it).
  @doc false
  def committed(user, vault, %Upload{} = up) do
    Repo.with_tenant(user.id, fn ->
      Repo.one(
        from(a in Attachments.scoped_live(user, vault),
          where: a.id == ^up.attachment_id and a.storage_key == ^up.storage_key
        )
      )
    end)
    |> unwrap()
    |> case do
      {:ok, %Attachment{} = att} -> Crypto.maybe_decrypt_attachment_fields(att, user)
      {:ok, nil} -> {:error, :not_found}
      err -> err
    end
  end

  @doc false
  # `complete/3` past the fetch. Public so a test can replay a stale session
  # struct, which is what a second concurrent caller holds.
  @spec complete_session(map(), map(), Upload.t(), keyword()) ::
          {:ok, Attachment.t()} | {:error, term()}
  def complete_session(user, vault, %Upload{} = up, opts \\ []) do
    with [] <- Enum.to_list(1..up.part_count) -- done(up),
         # Early quota refusal: no point assembling and reading back the file.
         :ok <- quota(user, vault, up),
         {:ok, file_key} <- file_key(user, up, up.attachment_id),
         {:ok, up} <- assemble(user, vault, up),
         {:ok, hash} <- content_hash(user, up, file_key) do
      result =
        case commit(user, vault, up, file_key, hash, opts) do
          {:unchanged, att} -> adopt(user, vault, up, att)
          other -> other
        end

      # A quota refusal is not retryable with this file: drop it. A stale
      # base_hash (#2163) keeps the session: it is assembled, so the client
      # can complete it again with the current hash without re-uploading.
      # An abandoned one expires like any other open session.
      _ =
        with {:error, {:storage_cap_reached, _, _}} <- result,
             do: drop(user, vault, up)

      result
    else
      missing when is_list(missing) -> {:error, {:missing_parts, missing}}
      {:error, {:storage_cap_reached, _, _}} = err -> refuse(user, vault, up.id, err)
      {:error, _} = err -> err
    end
  end

  @doc """
  Drops a session and whatever storage holds for it. Idempotent; a completed
  session is left alone (its blob is the committed attachment's).
  """
  @spec abort(map(), map(), Ecto.UUID.t()) :: :ok
  def abort(user, vault, upload_id) do
    case fetch(user, vault, upload_id, :any) do
      {:ok, up} -> drop(user, vault, up)
      {:error, :not_found} -> :ok
    end
  end

  @doc """
  Drops an abandoned session (the expiry sweep's entry point). Same path as
  `abort/3`, so a concurrent `complete/3` and the sweep cannot both act.
  """
  @spec expire(Upload.t()) :: :ok
  # A completed session's blob is the committed attachment's: the row only.
  def expire(%Upload{completed_at: %DateTime{}} = up) do
    {:ok, _} =
      Repo.with_tenant(up.user_id, fn ->
        Repo.delete_all(from(u in Upload, where: u.id == ^up.id and not is_nil(u.completed_at)))
      end)

    :ok
  end

  def expire(%Upload{} = up), do: drop(%{id: up.user_id}, %{id: up.vault_id}, up)

  # -- Private --

  defp cast_request(attrs) do
    {%{}, @request_types}
    |> Ecto.Changeset.cast(attrs, Map.keys(@request_types))
    |> Ecto.Changeset.validate_required([:path, :size_bytes])
    |> Ecto.Changeset.validate_number(:size_bytes, greater_than: 0)
    # Before the S3 multipart opens: a bad mtime costs no round trip.
    |> Engram.FileTime.validate(:mtime)
    |> Ecto.Changeset.apply_action(:insert)
  end

  # The chunked routes act on server-route sessions only; a client-sealed
  # one is `Engram.Attachments.Direct`'s (its parts are already sealed, and
  # storage, not the session row, holds their ETags). Abort takes either.
  defp fetch(user, vault, upload_id), do: fetch(user, vault, upload_id, false)

  @doc false
  # One session of `user` in `vault`: `direct?` true or false for that kind
  # only, `:any` for either. `{:error, :not_found}` for an id that is not a
  # UUID, another tenant's, or of the other kind.
  @spec fetch(map(), map(), term(), boolean() | :any) :: {:ok, Upload.t()} | {:error, :not_found}
  def fetch(user, vault, upload_id, direct?) do
    with {:ok, id} <- Ecto.UUID.cast(upload_id),
         {:ok, %Upload{} = up} <-
           Repo.with_tenant(user.id, fn ->
             Repo.one(from(u in scoped(user, vault), where: u.id == ^id))
           end)
           |> unwrap(),
         true <- direct? == :any or up.direct == direct? do
      {:ok, up}
    else
      _ -> {:error, :not_found}
    end
  end

  defp check_part(%Upload{part_count: count}, n, _size)
       when not is_integer(n) or n < 1 or n > count,
       do: {:error, :bad_part_number}

  defp check_part(%Upload{} = up, n, size),
    do: if(size == part_bytes(up, n - 1), do: :ok, else: {:error, :bad_part_size})

  # Segment `index` (0-based): `{sealed_offset, sealed_len, plain_len}`.
  defp range(%Upload{part_size: ps, size_bytes: total}, index),
    do: SegmentedCipher.segment_range(total, ps, index)

  defp part_bytes(%Upload{} = up, index), do: up |> range(index) |> elem(2)

  defp done(%Upload{parts: parts}),
    do: parts |> Map.keys() |> Enum.map(&String.to_integer/1) |> Enum.sort()

  @doc false
  # The session's file key, unwrapped under the user's DEK for `bound_id`.
  def file_key(user, %Upload{} = up, bound_id) do
    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, key} <-
           SegmentedCipher.unwrap_key(up.wrapped_file_key, up.file_key_nonce, dek, bound_id) do
      {:ok, key}
    else
      _ -> {:error, :decrypt_failed}
    end
  end

  @doc false
  def path_aad(upload_id), do: Crypto.aad_for_row(:attachment_uploads, :path, upload_id)

  @doc false
  def quota(user, vault, %Upload{} = up) do
    existing = Attachments.fetch_existing(user, vault.id, up.path_hmac)
    Attachments.validate_storage_cap(user, existing, up.size_bytes)
  end

  # `content_hash` v2 (`Attachments.content_hash/2`) of the whole plaintext,
  # read back one segment at a time (parts arrive out of order and can
  # repeat, so no running digest at PUT time). Opening each segment also
  # proves storage holds exactly what was sealed, in order, untruncated.
  defp content_hash(user, %Upload{} = up, file_key) do
    {:ok, content_key} = Crypto.dek_content_hash_key(user)

    # Unpinned: the key is this session's own (`Storage.object_key/3` on the
    # upload id), so no other write can have put a newer version there.
    object = %{
      storage_key: up.storage_key,
      version_id: nil,
      size_bytes: up.size_bytes,
      segment_size: up.part_size,
      segment_count: up.part_count,
      upload_id: up.id
    }

    case Attachments.read_back_digest(object, file_key) do
      {:ok, digest} -> {:ok, Attachments.content_hash(content_key, digest)}
      {:error, :segment_corrupt} -> {:error, {:storage, :segment_corrupt}}
      {:error, _} = err -> err
    end
  end

  # `up` was read when complete began, possibly minutes ago: a rotation that
  # finished since rewrapped the session row, not this struct. Refused on the
  # session's DEK version, here (before using the DEK) and again under the
  # locks; the client's retry reads the rewrapped session.
  @doc false
  # The session's row commit (`Attachments.commit_row/8` through the
  # identical check), shared by the chunked and the client-sealed complete.
  # `{:unchanged, live}` when the live row already holds these bytes.
  def commit(user, vault, %Upload{} = up, file_key, hash, opts) do
    with :ok <- Attachments.rotation_gate(user, up.dek_version),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user),
         {:ok, path} <- decrypt_path(up, dek) do
      write_attachment(user, vault, up, path, {dek, filter_key}, file_key, hash, opts)
    end
  end

  @doc false
  def decrypt_path(%Upload{} = up, dek) do
    case Envelope.decrypt(up.path_ciphertext, up.path_nonce, dek, path_aad(up.id)) do
      {:ok, path} -> {:ok, path}
      :error -> {:error, :decrypt_failed}
    end
  end

  defp write_attachment(user, vault, up, path, keys, file_key, hash, opts) do
    # Bytes the live row already holds (a retry after a lost response): keep
    # the row, as a single-request upload does. A folder moved since the
    # start may have left the row stored elsewhere (`Attachments.settle/3`).
    with :ok <- Attachments.settle(user, vault, [path]) do
      existing = Attachments.fetch_existing(user, vault.id, up.path_hmac)

      case Attachments.identical_or_changed(existing, hash, path, up.mime_type) do
        {:ok, att} ->
          {:unchanged, att}

        :changed ->
          opts = Attachments.own_write_opts(existing, hash, up.mime_type) ++ opts
          commit_attachment(user, vault, up, path, keys, file_key, hash, opts)
      end
    end
  end

  defp commit_attachment(user, vault, up, path, {dek, filter_key}, file_key, hash, opts) do
    basename_hmac = Crypto.hmac_field(filter_key, Links.basename_key(path))

    Attachments.commit_row(
      user,
      vault,
      path,
      up.path_hmac,
      up.size_bytes,
      up.dek_version,
      fn
        existing ->
          id = commit_id(user, vault, existing, up.attachment_id)

          # Marked completed first, in the same transaction as the row write: a
          # duplicate concurrent complete (or an abort that got there first)
          # finds no open session and rolls back.
          with :ok <- mark_completed(user, vault, up, id) do
            # A different row won the path since start (a single-request upload,
            # or the claimed row was deleted): bind the file key to the winner's
            # id. A 32-byte rewrap, not a re-encrypt.
            {wrapped, key_nonce} =
              if id == up.attachment_id,
                do: {up.wrapped_file_key, up.file_key_nonce},
                else: SegmentedCipher.wrap_key(file_key, dek, id)

            {:ok, id,
             %{
               content_hash: hash,
               mime_type: up.mime_type,
               size_bytes: up.size_bytes,
               mtime: Engram.FileTime.mtime(up),
               storage_key: up.storage_key,
               storage_version_id: up.storage_version_id,
               wrapped_file_key: wrapped,
               file_key_nonce: key_nonce,
               upload_id: up.id
             }
             |> Map.merge(pending_attrs(up))
             |> Map.merge(format_attrs(up))
             |> then(&Format.row_attrs(up.format, &1, user, vault))
             |> Map.merge(Attachments.path_attrs(dek, id, path, {up.path_hmac, basename_hmac}))}
          end
      end,
      if(up.direct, do: [{:direct, true} | opts], else: opts)
    )
  end

  # The row's segment layout, by the session's format. v2: one segment per
  # part. v3 (spec 2026-12-16 section 5): the plaintext layout (8 MiB
  # segments, packed into fewer parts), the sealed index and sealed size
  # the session holds.
  defp format_attrs(%Upload{format: 3} = up) do
    {:ok, segment_size, count} = SegmentedCipher.layout(up.size_bytes)

    %{
      segment_size: segment_size,
      segment_count: count,
      segment_index: up.segment_index,
      sealed_size: up.sealed_size
    }
  end

  defp format_attrs(%Upload{} = up),
    do: %{segment_size: up.part_size, segment_count: up.part_count}

  # A client-sealed write is committed pending its read-back (spec section
  # 4): `verified` is PUT as nil by key presence, the one write that does.
  # `commit_row/8` enqueues its `VerifyAttachment` in the same transaction.
  defp pending_attrs(%Upload{direct: true}),
    do: %{verified: nil, verify_requested_at: DateTime.utc_now(), verify_reenqueues: 0}

  defp pending_attrs(%Upload{}), do: %{}

  # The session committed nothing: the live row already held its bytes. The
  # session is completed onto that row's blob, so a retried complete answers
  # with it (`committed/3`) and expiry leaves the blob alone, and the
  # session's own blob is dropped. If another caller completed or dropped the
  # session first, it answers as a lost race and the blob is theirs.
  @doc false
  def adopt(user, vault, %Upload{id: id} = up, %Attachment{} = att) do
    now = DateTime.utc_now(:second)

    Repo.with_tenant(user.id, fn ->
      Repo.update_all(
        from(u in scoped(user, vault), where: u.id == ^id and is_nil(u.completed_at)),
        set: [
          completed_at: now,
          attachment_id: att.id,
          storage_key: att.storage_key,
          updated_at: now
        ]
      )
    end)
    |> unwrap()
    |> case do
      {:ok, {1, _}} ->
        # Best-effort, as in drop/3: the session is already completed onto
        # the live row, and these log their own failure. A client-sealed
        # session adopted before storage assembled it has no object, only
        # its multipart upload (spec section 5 step 3): aborted, so no
        # version is ever written.
        _ =
          if up.direct and is_nil(up.assembled_at),
            do: abort_storage(up.storage_key, up.s3_upload_id),
            else: delete_object(up.storage_key)

        {:ok, att}

      {:ok, {0, _}} ->
        {:error, :not_found}
    end
  end

  # The live row's id when one holds the path; else the id claimed at start,
  # unless a since-deleted row still owns it (tombstones keep their id).
  defp commit_id(_user, _vault, %Attachment{id: id}, _claimed), do: id

  defp commit_id(user, vault, nil, claimed) do
    {:ok, taken?} =
      Repo.with_tenant(user.id, fn ->
        Repo.exists?(from(a in Attachments.scoped(user, vault), where: a.id == ^claimed))
      end)
      |> unwrap()

    if taken?, do: Ecto.UUID.generate(), else: claimed
  end

  defp refuse(user, vault, upload_id, err) do
    # Already dropped or completed by another caller: nothing left to drop.
    _ = with {:ok, up} <- fetch(user, vault, upload_id), do: drop(user, vault, up)
    err
  end

  # Before assembly there is a multipart upload to abort; after it, an
  # object to delete. Deleting is harmless when nothing was assembled.
  # Storage is touched only by the caller whose delete removed the session
  # row (never a completed one): a stale duplicate must not delete a blob a
  # committed row now uses.
  @doc false
  def drop(user, vault, %Upload{} = up) do
    # Storage cleanup is best-effort and logs its own failures; a session
    # another caller dropped is theirs to clean up.
    _ =
      with :ok <- delete_session(user, vault, up) do
        if is_nil(up.assembled_at) do
          _ = abort_storage(up.storage_key, up.s3_upload_id)
          delete_object(up.storage_key)
        else
          # Belt and braces: a live row never shares a dropped session's key.
          unless referenced?(user, vault, up.storage_key), do: delete_object(up.storage_key)
        end
      end

    :ok
  end

  defp referenced?(user, vault, storage_key) do
    {:ok, found?} =
      Repo.with_tenant(user.id, fn ->
        Repo.exists?(
          from(a in Attachments.scoped(user, vault), where: a.storage_key == ^storage_key)
        )
      end)
      |> unwrap()

    found?
  end

  # `{:error, :not_found}` when another caller already completed or dropped
  # the session, so a duplicate complete rolls back instead of committing twice.
  defp mark_completed(user, vault, %Upload{id: id}, attachment_id) do
    now = DateTime.utc_now(:second)

    Repo.with_tenant(user.id, fn ->
      Repo.update_all(
        from(u in scoped(user, vault), where: u.id == ^id and is_nil(u.completed_at)),
        set: [completed_at: now, attachment_id: attachment_id, updated_at: now]
      )
    end)
    |> unwrap()
    |> case do
      {:ok, {1, _}} -> :ok
      {:ok, {0, _}} -> {:error, :not_found}
    end
  end

  # `{:error, :not_found}` when another caller already dropped the session or
  # complete committed it (a completed session's blob is the attachment's).
  defp delete_session(user, vault, %Upload{id: id}) do
    Repo.with_tenant(user.id, fn ->
      Repo.delete_all(
        from(u in scoped(user, vault), where: u.id == ^id and is_nil(u.completed_at))
      )
    end)
    |> unwrap()
    |> case do
      {:ok, {1, _}} -> :ok
      {:ok, {0, _}} -> {:error, :not_found}
    end
  end

  # Assembles the parts once. Recorded so a complete retried after a later
  # failure (readback, commit) does not re-assemble a multipart upload that
  # no longer exists.
  defp assemble(_user, _vault, %Upload{assembled_at: %DateTime{}} = up), do: {:ok, up}

  defp assemble(user, vault, %Upload{} = up) do
    with {:ok, version} <- complete_storage(up), do: mark_assembled(user, vault, up, version)
  end

  @doc false
  # Records that storage assembled the session's object, as `version`: the
  # marker a retried complete skips re-assembly on (the multipart upload no
  # longer exists). Ungated: a rotation lock refusing this bookkeeping (no
  # key material) would leave a session no retry can complete. The version
  # is the object the row will point at (a pinned download reads it).
  @spec mark_assembled(map(), map(), Upload.t(), String.t() | nil) :: {:ok, Upload.t()}
  def mark_assembled(user, vault, %Upload{} = up, version) do
    now = DateTime.utc_now(:second)

    {:ok, _} =
      RotationGate.ungated(fn ->
        Repo.with_tenant(user.id, fn ->
          Repo.update_all(from(u in scoped(user, vault), where: u.id == ^up.id),
            set: [assembled_at: now, storage_version_id: version, updated_at: now]
          )
        end)
      end)
      |> unwrap()

    {:ok, %{up | assembled_at: now, storage_version_id: version}}
  end

  defp start_multipart(storage_key) do
    case Storage.adapter().start_multipart(storage_key) do
      {:ok, id} -> {:ok, id}
      {:error, reason} -> storage_error("start", storage_key, reason)
    end
  end

  defp upload_part(%Upload{} = up, n, sealed) do
    case Storage.adapter().upload_part(up.storage_key, up.s3_upload_id, n, sealed) do
      {:ok, etag} -> {:ok, etag}
      {:error, reason} -> storage_error("part PUT", up.storage_key, reason)
    end
  end

  defp complete_storage(%Upload{} = up) do
    parts =
      up.parts
      |> Enum.map(fn {n, etag} -> %{part_number: String.to_integer(n), etag: etag} end)
      |> Enum.sort_by(& &1.part_number)

    case up.storage_key
         |> Storage.adapter().complete_multipart_upload(up.s3_upload_id, parts)
         |> Storage.written_version() do
      {:ok, version} -> {:ok, version}
      {:error, reason} -> storage_error("complete", up.storage_key, reason)
    end
  end

  # Best-effort cleanup: a failure leaves an unreferenced blob or multipart
  # upload (storage cost, not data loss), so it is logged, not raised.
  @doc false
  def abort_storage(storage_key, s3_upload_id) do
    case Storage.adapter().abort_multipart_upload(storage_key, s3_upload_id) do
      :ok -> :ok
      {:error, reason} -> storage_error("abort", storage_key, reason)
    end
  end

  defp delete_object(storage_key) do
    case Storage.adapter().delete(storage_key) do
      :ok -> :ok
      {:error, reason} -> storage_error("delete", storage_key, reason)
    end
  end

  @doc false
  def storage_error(op, storage_key, reason) do
    reason_str = Metadata.safe_reason(reason)

    Logger.error(
      "attachment chunked upload storage #{op} failed: #{reason_str}",
      Metadata.with_category(:error, :sync, storage_key: storage_key, reason: reason_str)
    )

    {:error, {:storage, reason}}
  end

  defp unwrap({:ok, {:ok, result}}), do: {:ok, result}
  defp unwrap({:ok, {:error, _} = err}), do: err
  defp unwrap({:ok, result}), do: {:ok, result}
  defp unwrap({:error, _} = err), do: err
end
