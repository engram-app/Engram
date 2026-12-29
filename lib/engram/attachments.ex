defmodule Engram.Attachments do
  @moduledoc """
  Attachments context — CRUD for binary file attachments.
  All operations are tenant-scoped via Repo.with_tenant/2.

  Binary storage goes to the configured S3-compatible adapter
  (MinIO locally, Tigris in prod). Ciphertext only: `encryption_version`
  1 is one DEK-sealed blob (single-request uploads), 2 is segmented under a
  per-file key (`Engram.Attachments.SegmentedCipher`, chunked uploads).
  """

  import Ecto.Query
  import Engram.Pager, only: [keyset_gt: 4]

  alias Engram.Attachments.Attachment
  alias Engram.Attachments.BulkUpdate
  alias Engram.Attachments.DownloadCopies
  alias Engram.Attachments.Format
  alias Engram.Attachments.Location
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Verify
  alias Engram.Batch
  alias Engram.Billing
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.RotationGate
  alias Engram.Crypto.RowFormat
  alias Engram.Folders.Drift
  alias Engram.Folders.Rows
  alias Engram.Links
  alias Engram.Logger.Metadata
  alias Engram.MoveClash
  alias Engram.Notes
  alias Engram.Notes.Enqueue
  alias Engram.Notes.Helpers
  alias Engram.Notes.Name
  alias Engram.Notes.PathSanitizer
  alias Engram.Notes.Unreadable
  alias Engram.Notes.VaultScanCache
  alias Engram.Pager
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Storage.MimeWhitelist
  alias Engram.Sync.Broadcast
  alias Engram.Trash
  alias Engram.Vaults.SeqGate
  alias Engram.Workers.ReconcileAttachmentBlobs

  @doc """
  Composable tenant-scope query: `Attachment` rows owned by `user` in `vault`
  (struct or bare vault id). This predicate IS the multi-tenant isolation
  boundary — attachment queries must compose from `scoped/2` /
  `scoped_live/2`; `tenant_scope_lint_test.exs` flags hand-inlined
  `user_id == ^` predicates so a dropped clause can't slip in.
  """
  @spec scoped(map(), map() | term()) :: Ecto.Query.t()
  def scoped(user, %{id: vault_id}), do: scoped(user, vault_id)

  def scoped(user, vault_id) do
    from(a in Attachment, where: a.user_id == ^user.id and a.vault_id == ^vault_id)
  end

  @doc "`scoped/2` plus `is_nil(deleted_at)` — live (non-tombstoned) rows only."
  @spec scoped_live(map(), map() | term()) :: Ecto.Query.t()
  def scoped_live(user, vault) do
    from(a in scoped(user, vault), where: is_nil(a.deleted_at))
  end

  @doc "Which of `ids` are live attachments of `vault`: neither deleted nor in the trash."
  @spec live_ids(map(), map(), [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def live_ids(_user, _vault, []), do: []

  def live_ids(user, vault, ids) do
    Repo.with_tenant!(user.id, fn ->
      Repo.all(from(a in scoped_live(user, vault), where: a.id in ^ids, select: a.id))
    end)
  end

  # Each lost race re-encrypts and re-PUTs once, outside the transaction. Two
  # in a row means the path is being rewritten as fast as we can seal it; the
  # caller gets a 409 and retries against whatever won.
  @reprepare_attempts 2

  @doc """
  Whether `user`'s plan has attachments at all: `{:error,
  :attachments_disabled}` (the 402 `attachments_disabled`) when not.
  """
  @spec attachments_feature(map()) :: :ok | {:error, :attachments_disabled}
  def attachments_feature(user) do
    case Billing.check_feature(user, :attachments_enabled) do
      :ok -> :ok
      {:error, :feature_not_available} -> {:error, :attachments_disabled}
    end
  end

  @doc """
  Refuses to put an attachment at a note's path (`PathSanitizer.note_file?/1`):
  a syncing client writes an attachment's bytes straight over the local file
  at its path, so one at `todo.md` replaces the user's note.

  The one rule for every write to a path: uploads on every route (at the
  start, and again at the commit for a session opened before this rule) and
  moves. A row stored there before the rule gets no exception, not even for
  the bytes it holds: every write announces an upsert, which devices then
  download over the note. Such a row still reads and deletes, and a folder
  rename is not gated, so it cannot block one.
  """
  @spec note_path_gate(String.t()) :: :ok | {:error, :note_path}
  def note_path_gate(path),
    do: if(PathSanitizer.note_file?(path), do: {:error, :note_path}, else: :ok)

  @doc "What a user or an agent is told for a `:note_path` refusal."
  @spec note_path_message() :: String.t()
  def note_path_message,
    do: "Markdown (.md) and canvas (.canvas) files are notes and cannot be stored as attachments."

  @doc """
  The plan gates one attachment write of `mime` must pass, in every caller
  (REST, plugin, web, MCP, workers): attachments on the plan, then the
  text-only gate. Runs before `MimeWhitelist.check/2`, so a text-only user
  sending `.exe` gets the upgrade answer (402), not the blocklist one (415).
  Lives here, not in a controller or plug, so a worker calling
  `upsert_attachment/3`, `Uploads.start/3` or `Direct.start/4` meets it too
  (spec 2026-12-18 section 8.6).
  """
  @spec plan_gate(map(), String.t() | nil) ::
          :ok | {:error, :attachments_disabled | :attachment_must_be_text}
  def plan_gate(user, mime) do
    with :ok <- attachments_feature(user) do
      if text_only?(user) and not text_mime?(mime),
        do: {:error, :attachment_must_be_text},
        else: :ok
    end
  end

  # Routes through the single source of truth rather than re-deriving the
  # answer, so this gate cannot disagree with the `plan_state/1` payload the
  # plugin pre-gates on (see `Billing.attachments_all_types?/1`).
  @doc "Whether `user`'s plan stores text attachments only."
  @spec text_only?(Engram.Accounts.User.t()) :: boolean()
  def text_only?(user), do: not Billing.attachments_all_types?(user)

  @doc """
  Whether `mime` is text for the text-only gate. Same normalizer as the
  upload gate and `inline_safe?/1`, so `" text/plain"` is text here exactly
  when `MimeWhitelist.check/2` considers it text.
  """
  @spec text_mime?(String.t() | nil) :: boolean()
  def text_mime?(nil), do: false

  def text_mime?(mime) when is_binary(mime),
    do: String.starts_with?(MimeWhitelist.normalize(mime), "text/")

  @doc """
  Upserts an attachment. Takes raw bytes under the atom key `:content`, or
  base64 under `content_base64`. Detects MIME type, computes hash.
  Returns {:ok, attachment} or {:error, reason}.

  The plan gates (`plan_gate/2`), path, blocklist and size run here for
  every caller. `no_replace: true` in `attrs` refuses `:exists` when the
  path already holds a different live file (`commit_row/8`).
  """
  def upsert_attachment(user, vault, attrs) do
    path = (attrs["path"] || attrs[:path]) |> PathSanitizer.sanitize()
    mtime = attrs["mtime"] || attrs[:mtime]
    explicit_mime = attrs["mime_type"] || attrs[:mime_type]

    with {:ok, plaintext} <- attachment_bytes(attrs),
         # Security boundary: enforced HERE, not (only) in the controller —
         # MCP tools, Oban jobs, and console callers must hit the same gate.
         :ok <- PathSanitizer.check(path),
         :ok <- plan_gate(user, explicit_mime || MimeWhitelist.detect_mime(path)),
         :ok <- MimeWhitelist.check(explicit_mime || MimeWhitelist.detect_mime(path), path),
         :ok <- note_path_gate(path),
         :ok <- validate_size(byte_size(plaintext), user),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         # Before any key is derived: commit_row/8 refuses if a rotation
         # moved the DEK since (`RotationGate.check/2`).
         dek_version = RotationGate.dek_version(user.id),
         {:ok, filter_key} <- Crypto.dek_filter_key(user),
         path_hmac = Crypto.hmac_field(filter_key, path),
         :ok <- settle(user, vault, [path]),
         # Pre-lock window: probable-id read, cap check, encrypt, and the S3
         # PUT all run WITHOUT holding a pool transaction or the advisory
         # lock — a slow multi-MB upload must not pin a DB connection
         # (POOL_SIZE defaults to 10; a handful of concurrent uploads used to
         # starve the whole API). The locked transaction below re-checks
         # `existing` and repairs the rare race.
         existing0 = fetch_existing(user, vault.id, path_hmac),
         {:ok, content_key} <- Crypto.dek_content_hash_key(user),
         content_hash = content_hash(content_key, SegmentedCipher.plaintext_digest([plaintext])),
         # Re-offering bytes the server already holds is a no-op. Returning the
         # live row here skips the encrypt, the S3 PUT, the locked row write
         # AND the "upsert" broadcast every peer would otherwise chase. See
         # `identical_or_changed/4`.
         :changed <-
           identical_or_changed(existing0, content_hash, path, explicit_mime) do
      basename_hmac = Crypto.hmac_field(filter_key, Links.basename_key(path))

      att_id0 =
        case existing0 do
          nil -> Ecto.UUID.generate()
          %Attachment{id: id} -> id
        end

      # Every write stores its ciphertext under a fresh key, never over the
      # live row's blob: this PUT runs before the lock, and a refusal under
      # the lock must leave the live row and its bytes as they were. On
      # commit the row moves to the new key and commit_row/8 releases the
      # old blob; on any refusal the new blob is deleted.
      key = Storage.object_key(user.id, vault.id, Ecto.UUID.generate())
      mime = explicit_mime || MimeWhitelist.detect_mime(path)

      # Format v2 (spec 2026-12-09 section 8 step 1): segments under a fresh
      # per-file key, bound to a fresh upload id, exactly what a chunked or
      # client-sealed upload stores. Sealed once: the row id is bound only
      # into the 32-byte key wrap, never into the segments.
      file_key = SegmentedCipher.new_file_key()
      upload_id = Ecto.UUID.generate()

      prepare = fn id, sealing ->
        prepare_upload(
          user,
          vault,
          id,
          path,
          {path_hmac, basename_hmac},
          Map.merge(sealing, %{
            content_hash: content_hash,
            mime_type: mime,
            size_bytes: byte_size(plaintext),
            mtime: mtime,
            storage_key: key
          }),
          file_key
        )
      end

      with :ok <- precheck_storage_cap(user, existing0, byte_size(plaintext)),
           :ok <- if(attrs[:folder_checked], do: :ok, else: precheck_folder(user, vault, path)),
           {:ok, part_size, count, sealed} <- seal(plaintext, file_key, upload_id),
           sealing = %{upload_id: upload_id, segment_size: part_size, segment_count: count},
           {:ok, attrs0} <- prepare.(att_id0, sealing),
           {:ok, version} <- store_external(key, sealed, mime) do
        # The object version this PUT wrote: what a pinned download reads.
        sealing = Map.put(sealing, :storage_version_id, version)
        attrs0 = Map.put(attrs0, :storage_version_id, version)

        # T3-audit H1 — the file key's wrap binds the row id, so if the locked
        # re-read finds a different row holding the path, rewrap for its id
        # (32 bytes; the stored segments bind the upload id, not the row).
        # The locked transaction refuses with `{:reprepare, id}` and this
        # runs after it rolled back.
        reprepare = fn id -> prepare.(id, sealing) end

        commit = fn id, prepared_attrs ->
          commit_row(
            user,
            vault,
            path,
            path_hmac,
            byte_size(plaintext),
            dek_version,
            fn
              %Attachment{id: ^id} ->
                {:ok, id, prepared_attrs}

              %Attachment{id: other} ->
                {:error, {:reprepare, other}}

              # The row read before the lock was deleted (or moved) since: its
              # id stays taken by the tombstone, so a fresh row needs a fresh
              # id (as `Uploads` does for a claimed id).
              nil when existing0 != nil and id == att_id0 ->
                {:error, {:reprepare, Ecto.UUID.generate()}}

              nil ->
                {:ok, id, prepared_attrs}
            end,
            existing0
            |> own_write_opts(content_hash, attrs0.mime_type)
            |> Notes.put_base_hash_opt(attrs)
            |> Keyword.put(:no_replace, attrs[:no_replace] == true)
          )
        end

        deleting_blob_on_raise(user, vault, key, fn ->
          commit_prepared(commit, reprepare, att_id0, attrs0, @reprepare_attempts)
        end)
        |> case do
          {:ok, _} = ok ->
            ok

          # The live row already holds these bytes: this upload's blob is unused.
          {:unchanged, att} ->
            delete_external(key)
            {:ok, att}

          {:error, _} = err ->
            delete_external(key)
            err
        end
      end
    end
  end

  defp commit_prepared(commit, reprepare, id, attrs, attempts) do
    case commit.(id, attrs) do
      {:error, {:reprepare, new_id}} when attempts > 0 ->
        with {:ok, attrs1} <- reprepare.(new_id),
             do: commit_prepared(commit, reprepare, new_id, attrs1, attempts - 1)

      {:error, {:reprepare, _}} ->
        {:error, :conflict}

      done ->
        done
    end
  end

  # A raise in the locked write (a constraint) must not orphan the fresh blob. Deleted only while no row
  # points at it, so a raise after the commit cannot reach a live blob. The
  # raise is often the rotation gate refusing the write; the check is a read
  # and runs ungated, or it would raise the same way and skip the delete.
  defp deleting_blob_on_raise(user, vault, key, fun) do
    fun.()
  rescue
    e ->
      unless RotationGate.ungated(fn -> blob_referenced?(user, vault, key) end),
        do: delete_external(key)

      reraise e, __STACKTRACE__
  end

  @doc false
  # Whether any row of `user` in `vault` (tombstones included: they keep
  # their blob for restore) points at `key`. Also the seal job's guard
  # before it deletes its sealed object (`Engram.Attachments.Seal`).
  def blob_referenced?(user, vault, key) do
    Repo.with_tenant!(user.id, fn ->
      Repo.exists?(from(a in scoped(user, vault), where: a.storage_key == ^key))
    end)
  end

  @doc false
  # The locked row write shared by single-request uploads (above) and chunked
  # ones (`Engram.Attachments.Uploads.complete/3`). Takes the per-path
  # advisory lock, re-reads the live row at `path_hmac`, then (capped plans
  # only) takes the per-user quota lock and re-checks the storage cap for
  # `size` against live usage (two uploads to different paths would otherwise
  # both pass). Then hands the live row (or nil) to `build`, which returns
  # `{:ok, insert_id, attrs}`; `insert_id` is used only when no live row holds
  # the path. Lock order: path, quota, vault row, users row. All auto-release
  # on commit/rollback, and an `{:error, reason}` from `build` rolls back.
  # `build` runs under the vault lock, so it must not do I/O: a caller that
  # needs to re-encrypt or re-PUT refuses (`{:error, {:reprepare, id}}`) and
  # retries after the rollback, as upsert_attachment/3 does.
  #
  # `opts[:base_hash]` (#2163) is the `content_hash` the writer last read, the
  # same compare-and-swap guard `Notes.upsert_note/4` takes: a live row whose
  # hash moved since refuses with `{:error, {:stale_base, live_row}}`, unless
  # it moved to `opts[:content_hash]`, the hash of the bytes being written.
  #
  # A live row that already holds those bytes (same hash and `opts[:mime_type]`)
  # is left as it is: `{:unchanged, live_row}`, no write, no blob release, no
  # broadcast, `build` never called. The caller drops its own blob. This is the
  # concurrent own-write retry; a sequential one returns before the lock (see
  # `identical_or_changed/4`). `opts[:rewrite_key]` names a row the caller
  # already probed and must rewrite anyway (its blob is missing): a live row
  # still on that key is written, not kept. Any other row is kept only once
  # its blob is confirmed present, probed outside the gate and the
  # transaction (`{:verify_blob, live}`, then one more commit).
  #
  # `opts[:no_replace]` (an upload link's write) refuses `{:error, :exists}`
  # when the path holds a live row this write would replace; the
  # `{:unchanged, live}` no-op above still wins for the same bytes.
  #
  # After commit: releases the replaced row's blob when the new write moved
  # the row to a different storage key, then broadcasts the upsert.
  @spec commit_row(
          map(),
          map(),
          String.t(),
          binary(),
          non_neg_integer(),
          integer() | nil,
          (Attachment.t() | nil ->
             {:ok, Ecto.UUID.t(), map()}
             | {:error, term()}),
          keyword()
        ) ::
          {:ok, Attachment.t()} | {:unchanged, Attachment.t()} | {:error, term()}
  def commit_row(user, vault, path, path_hmac, size, dek_version, build, opts \\ []) do
    # Read once, before the transaction, and used for both the lock and the
    # check, so a plan change in between cannot run the SUM without the lock.
    # An unlimited plan has no cap to serialize: no quota lock, no SUM.
    limit = Billing.effective_limit(user, :attachment_bytes_cap)

    # Gate outermost (see SeqGate): waiters queue without a pool connection.
    # shed_on_bound: the path and quota advisory locks run outside a tenant
    # leg, so a request lock_timeout there must still shed as a 429.
    gated = fn opts ->
      SeqGate.with_vault(vault.id, fn ->
        Repo.shed_on_bound(fn ->
          commit_txn(user, vault, {path, path_hmac, size}, dek_version, build, limit, opts)
        end)
      end)
    end

    case gated.(opts) do
      # An own-write candidate whose blob is unconfirmed: probed here, with no
      # gate, transaction or connection held (S3 I/O), then committed once
      # more with the answer.
      {:error, {:verify_blob, live}} ->
        # A missing blob replaces the caller's `rewrite_key`: that key's row
        # was already judged for a rewrite, and any row back on it fails the
        # `verified_key` match on the second commit and is written anyway.
        key = if blob_present?(live), do: :verified_key, else: :rewrite_key
        gated.(Keyword.merge(opts, [{key, live.storage_key}, verify_blob: false]))

      result ->
        result
    end
    |> case do
      {:ok, {att, :unchanged}} ->
        {:unchanged, att}

      {:ok, {att, existing}} ->
        :ok = release_replaced_blob(user, vault, path_hmac, existing, att)

        # Real-time notification (Engram#942) — create/upload previously had
        # NO live signal at all (only delete and move broadcast), so peers
        # only ever saw a new/changed attachment via the next manual pull.
        # The plugin's WebSocket handler already fetches + materializes any
        # attachment "upsert" event, so no plugin change is needed.
        #
        # Not for a client-sealed write: it is pending, and every peer that
        # GETs it would get 503 and drop the event. Its verdict announces it
        # (spec 2026-12-09 section 4).
        unless opts[:direct], do: broadcast_attachment(user.id, vault.id, "upsert", path, att)
        {:ok, att}

      {:error, _} = err ->
        err
    end
  end

  defp commit_txn(user, vault, {path, path_hmac, size}, dek_version, build, limit, opts) do
    Repo.transaction(fn ->
      :ok = acquire_path_lock(user.id, path_hmac)
      existing = fetch_existing(user, vault.id, path_hmac)

      # The stale-base and own-write checks run before the cap check: a stale
      # request is a 409 (a chunked session is kept for the retry), and an
      # own-write retry is a no-op, whatever the quota. A rotation is refused
      # first, from an unlocked read (the users row lock must come after the
      # vault row's, below): across a rotation the incoming hash is under the
      # old content key and can never match, so the refusal must be the
      # rotation, not a stale base. The locked gate below stays authoritative.
      #
      # The cap check (a user-wide SUM) is serialized by the per-user quota
      # lock, so it runs BEFORE the vault row lock that every writer of the
      # vault waits on.
      with :ok <- note_path_gate(path),
           :ok <- rotation_gate(user, dek_version, false),
           :ok <- base_hash_gate(existing, path, opts[:base_hash], opts[:content_hash]),
           :write <- own_write(existing, opts),
           # After `own_write/2`, on its `:write` branch only: a live row that
           # already holds these bytes stays the `:unchanged` no-op, so a
           # retry after its own commit reads success, not `:exists`.
           :ok <- no_replace_gate(existing, opts),
           :ok <- quota_check(user, limit, existing, size),
           # The vault row BEFORE the users row (rotation_gate's FOR SHARE):
           # an account delete deletes vaults then users, so users-then-vault
           # here was a 40P01 cycle with it (#2339). write_row's next_seq!
           # re-enters this lock.
           :ok <- Repo.with_tenant!(user.id, fn -> Engram.Vaults.lock_seq!(vault.id) end),
           :ok <- direct_refusal(user, existing, opts),
           # Under the vault lock no folder moves (`settle_count/3`): heal the
           # path here, in the write's transaction. A row it repointed onto
           # the path is not the `existing` the gates above judged: a
           # retryable conflict, and the retry's pre-lock settle already
           # finds it in place.
           :ok <- settle_unchanged(user, vault, path),
           # Under the locks and before anything is written: a row committed
           # after a DEK rotation's sweep went by would stay under the
           # retiring key.
           :ok <- rotation_gate(user, dek_version),
           {:ok, insert_id, attrs} <- build.(existing),
           {:ok, att} <- write_row(user, existing, insert_id, {attrs, dek_version}, path),
           :ok <- enqueue_verify(att, opts) do
        # Phase B.3: path is virtual — splice the plaintext we already have
        # onto the returned struct so callers can read att.path without a
        # second decrypt round-trip.
        {%{att | path: path}, existing}
      else
        {:unchanged, live} -> {%{live | path: path}, :unchanged}
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # A client-sealed write (`opts[:direct]`) never lands on a row whose
  # read-back failed (spec 2026-12-09 section 4): that path heals through the
  # server route only, or a client with a sealing bug would loop. Re-read
  # right after `lock_seq!`, the lock the verify verdict takes, so a verdict
  # committed while this write waited (on the quota lock, or between the
  # caller's pre-S3 check and here) is seen. Terminal for the session.
  defp direct_refusal(user, %Attachment{id: id}, opts) do
    if opts[:direct] do
      state =
        Repo.with_tenant!(user.id, fn ->
          Repo.one(
            from(a in Attachment,
              where: a.id == ^id,
              select: %Attachment{
                verified: a.verified,
                storage_key: a.storage_key,
                storage_key_fp: a.storage_key_fp
              }
            )
          )
        end)

      if state && verified_state(state) == false,
        do: {:error, :direct_refused_unverified},
        else: :ok
    else
      :ok
    end
  end

  defp direct_refusal(_user, nil, _opts), do: :ok

  # A client-sealed write's read-back job, inserted in the commit's own
  # transaction (Oban's repo is `Engram.Repo`): a pending row always has a
  # job, and a rolled-back commit leaves none (spec section 4).
  defp enqueue_verify(%Attachment{} = att, opts),
    do: if(opts[:direct], do: enqueue_verify(att), else: :ok)

  defp enqueue_verify(%Attachment{} = att) do
    {:ok, _job} = Oban.insert(Verify.job(att))
    :ok
  end

  # The notes stale-base check (`Notes.stale_base?/3`): a live row that already
  # holds the incoming bytes passes, so a retry after a lost response is not
  # refused as a conflict with itself. No live row means no check, as for
  # notes; the resurrection risk is #2311. Decides under the path lock
  # (`commit_row/8`); `Direct` also asks it early, before S3 assembles.
  @doc false
  @spec base_hash_gate(Attachment.t() | nil, String.t(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, {:stale_base, Attachment.t()}}
  def base_hash_gate(%Attachment{content_hash: current} = live, path, base, incoming) do
    if Notes.stale_base?(current, base, incoming) do
      # Distinct greppable key, as `note_stale_base_rejected`.
      require Logger

      Logger.warning(
        "attachment_stale_base_rejected",
        Metadata.with_category(:warning, :sync,
          user_id: live.user_id,
          vault_id: live.vault_id,
          attachment_id: live.id
        )
      )

      {:error, {:stale_base, %{live | path: path}}}
    else
      :ok
    end
  end

  def base_hash_gate(_existing, _path, _base, _incoming), do: :ok

  @doc false
  # The `commit_row/8` opts that let an upload of bytes the live row already
  # holds keep that row (see `commit_row/8`). `probed` is the row the caller's
  # `identical_or_changed/4` judged before the lock, or nil.
  def own_write_opts(probed, content_hash, mime_type) do
    [
      content_hash: content_hash,
      mime_type: mime_type,
      rewrite_key: probed && probed.storage_key
    ]
  end

  defp own_write(%Attachment{content_hash: hash, mime_type: mime, storage_key: key} = live, opts)
       when is_binary(hash) do
    # No I/O here (under the gate and the transaction): a row whose blob is
    # not yet confirmed rolls back to `commit_row/8`, which probes it outside
    # and commits again. A missing blob writes the upload, so the bytes in
    # hand are never discarded; a row that moved again on the second commit
    # is written too.
    cond do
      hash != opts[:content_hash] or mime != opts[:mime_type] or key == opts[:rewrite_key] ->
        :write

      key == opts[:verified_key] ->
        {:unchanged, live}

      Keyword.get(opts, :verify_blob, true) ->
        {:error, {:verify_blob, live}}

      true ->
        :write
    end
  end

  defp own_write(_existing, _opts), do: :write

  # `opts[:no_replace]` (an upload link's session, spec 2026-12-18 section
  # 4.5): under the path lock, a live row at the path refuses the write.
  # Absent, nothing changes for REST, plugin or web overwrites.
  defp no_replace_gate(%Attachment{}, opts) do
    if opts[:no_replace] == true, do: {:error, :exists}, else: :ok
  end

  defp no_replace_gate(nil, _opts), do: :ok

  @doc """
  `{:error, :rotation_in_progress}` while a DEK rotation holds the user (read
  fresh, never from a cached struct), or, given `dek_version`, once one has
  completed since the caller read that version. Inside a transaction it also holds the
  user row against a rotation starting before the caller commits
  (`RotationGate.check/2`); `share_lock: false` skips that lock for an early,
  advisory read. Fails closed on a missing user.
  """
  @spec rotation_gate(map(), integer() | nil, boolean()) ::
          :ok | {:error, :rotation_in_progress}
  def rotation_gate(user, dek_version \\ nil, share_lock \\ Repo.in_transaction?()) do
    opts = [share_lock: share_lock]
    opts = if dek_version, do: [{:dek_version, dek_version} | opts], else: opts

    case RotationGate.check(user.id, opts) do
      :ok -> :ok
      {:error, _} -> {:error, :rotation_in_progress}
    end
  end

  @doc false
  # Per-user lock serializing the storage-cap check with the row write.
  # Hashed by `Repo.advisory_lock!/1`, a different derivation from
  # acquire_path_lock/2's, so the two keyspaces do not meet by construction.
  def quota_lock_id(user_id), do: "attachment_quota:" <> user_id

  # Every write moves the row to a fresh storage key (single-request and
  # chunked alike), which leaves the old blob unreferenced. Deleted under the
  # path lock, and only if the live row has not since been pointed back at
  # it.
  #
  # ponytail: path lock only. A concurrent move of the row to another path
  # plus a single-request upload there is not serialized against this
  # delete; lock on the row id if that ever shows up.
  defp release_replaced_blob(
         user,
         vault,
         path_hmac,
         %Attachment{storage_key: old},
         %Attachment{storage_key: new}
       )
       when is_binary(old) and old != new do
    {:ok, :ok} =
      Repo.transaction(fn ->
        :ok = acquire_path_lock(user.id, path_hmac)

        # After commit (#2159): built in, so a caller that ever nests the
        # upload in a longer transaction cannot delete a blob its rollback
        # would point the row back at.
        case fetch_existing(user, vault.id, path_hmac) do
          %Attachment{storage_key: ^old} -> :ok
          _ -> Repo.after_commit(fn -> delete_external(old) end)
        end
      end)

    :ok
  end

  defp release_replaced_blob(_user, _vault, _path_hmac, _existing, _att), do: :ok

  # `{:ok, att}` when the stored bytes are already the offered bytes (the `with`
  # above short-circuits and returns it); `:changed` otherwise.
  #
  # Why this exists: on 2026-08-21 a single looping Obsidian client re-uploaded
  # the same 667 attachments for 90 minutes and held prod at ~30% CPU on a
  # 0.5-vCPU task. Every request was individually legal and no limit came close
  # — the loop ran at ~1 req/s against a 30 rps cap, and a bytes/minute cap
  # would not have helped either (it moved ~45 MB/min, well UNDER a legitimate
  # first sync's ~240 MB/min). Rate is not what separates a loop from a bulk
  # import; redundancy is.
  #
  # Gated on the effective MIME as well as the bytes. Content alone is NOT
  # enough: re-uploading identical bytes with a corrected `mime_type` is the
  # documented way to fix a mis-detected type, and short-circuiting on content
  # alone silently discarded that correction while returning 200 with the OLD
  # type. A MIME change falls through to the full write — wasteful for a
  # metadata-only edit, but rare, and obviously correct.
  #
  # `mtime` deliberately does NOT gate. It is client-reported metadata that no
  # read path consults: the plugin's `applyAttachmentChange` decides by
  # comparing BYTES, not mtime, so a preserved-old mtime cannot strand or loop
  # a client. Gating on it would spend a full re-encrypt + PUT on a field
  # nothing reads.
  #
  # Trusts the row only once the blob is confirmed present (#2159): if the
  # object is gone behind a live row, the identical upload falls through to
  # the full write, which seals the bytes under a fresh key exactly as any
  # upload does and repoints the row. On a backend with no versions to
  # restore from, the client's matching local copy is the only source left.
  # Costs one HEAD per identical re-upload.
  @doc false
  def identical_or_changed(nil, _content_hash, _path, _explicit_mime), do: :changed

  def identical_or_changed(
        %Attachment{content_hash: stored} = att,
        content_hash,
        path,
        explicit_mime
      )
      when is_binary(stored) do
    effective_mime = explicit_mime || MimeWhitelist.detect_mime(path)

    with true <- att.mime_type == effective_mime,
         # Not a secret comparison — both sides are HMACs over content the
         # caller just supplied, so there is no oracle to time. Plain `==`.
         true <- stored == content_hash,
         true <- blob_present?(att) do
      # `path` is virtual (Phase B.3); splice it on so this return is
      # shape-identical to the write path's.
      {:ok, %{att | path: path}}
    else
      _ -> :changed
    end
  end

  def identical_or_changed(_existing, _content_hash, _path, _explicit_mime), do: :changed

  # A failed read-back (spec 2026-12-09 section 4) is a row whose blob is
  # missing, the #2159 rule, before any HEAD: every gate that keeps a live
  # row asks this one predicate, so an identical upload rewrites it.
  defp blob_present?(%Attachment{storage_key: key} = att) when is_binary(key) do
    if verified_state(att) == false, do: false, else: probe_blob(att, key)
  end

  defp blob_present?(att), do: blob_healing(att)

  defp probe_blob(att, key) do
    case Storage.presence(key) do
      :present ->
        true

      :missing ->
        blob_healing(att)

      # Treat as absent: the bytes are in hand, so a full write is safe
      # (idempotent, re-seals the blob) and the upload still succeeds.
      # Skipping the write on an unknown answer could leave a lost blob lost.
      {:error, reason} ->
        require Logger

        Logger.warning(
          "attachment blob probe failed, rewriting the identical upload",
          Metadata.with_category(:warning, :sync,
            attachment_id: att.id,
            reason: Metadata.safe_reason(reason)
          )
        )

        false
    end
  end

  # false: the identical upload proceeds as a full write and restores it.
  defp blob_healing(att) do
    require Logger

    Logger.info(
      "attachment blob healed from client",
      Metadata.with_category(:info, :sync, attachment_id: att.id) |> Metadata.ship_to_loki()
    )

    false
  end

  @doc """
  Before a write at `paths` (S6 step 6, `Engram.Attachments.Location`): in a
  vault holding a folder moved without a cascade, repoints each attachment
  stored at one of `paths` but shown elsewhere (it holds the unique slot
  the write needs), or shown at one of them but stored elsewhere, to its
  shown path: the stored path columns only, fenced on what was read, the
  notes twin of `Engram.Notes.free_stale_slot/5`. No tombstone, no
  broadcast, no folder row, no seq, no link job: the row was already shown
  there, so for every reader nothing moved. Every write then finds its row
  by the stored path key, as before. A plugin older than S4 that still
  holds the stored path keeps that copy (the accepted orphan gap of the
  moved-folder feed); nothing tells it to trash a path that may hold an
  unrelated file by now.

  One probe (`Location.named?/2`) in any other vault. In a moved vault a
  fixed number of statements for the whole batch (`Location.stale_rows/4`),
  plus one fenced update per stale row (none in steady state), in one
  transaction, freeing a chain of at most `Engram.Notes.Location.stale_chain_depth/0`
  held slots.

  Fails closed: `{:error, :conflict}` (retryable) when a stale row cannot be
  repointed (its shown slot is held by a row shown there, or the chain is
  deeper than the cap), so the write never lands on another file's row.

  Every write runs it in its own transaction (`settled/4`, and under the
  path lock in `commit_row/8`), so a folder moved between the heal and the
  write cannot leave the write on a row stored elsewhere. The pre-lock
  calls (upload start, the upsert's cheap checks) are best effort only.
  """
  @spec settle(map(), map(), [String.t()]) :: :ok | {:error, :conflict}
  def settle(_user, _vault, []), do: :ok

  def settle(user, vault, paths) do
    with {:ok, _repointed} <- settle_count(user, vault, paths), do: :ok
  end

  # `settle/3`, saying how many rows it repointed: `{:ok, n}` or the conflict.
  #
  # Lock order (#2339): the vault row (`Vaults.lock_seq!/1`) BEFORE the first
  # attachment row a repoint locks, as every writer and the cascading folder
  # rename take them (vault, then rows). Repointing first and taking the vault
  # in the write's `next_seq!` after it was the reverse order: a deadlock with
  # a concurrent cascade (40P01). Holding the vault lock also means no folder
  # moves between the heal and the write that follows in the same transaction
  # (a rename takes the same lock).
  defp settle_count(user, vault, paths) do
    vid = vault_id(vault)

    with true <- Location.named?(user.id, vid),
         dek when is_binary(dek) <- Crypto.dek_or_nil!(user) do
      filter_key = Crypto.dek_filter_key_from_bytes(dek)

      Repo.with_tenant!(user.id, fn ->
        user
        |> stale_at(vid, filter_key, paths)
        |> repoint_all(user, vid, {dek, filter_key})
      end)
    else
      # No moved folder in the vault, or no key yet (nothing to repoint). A key
      # that does not load raises: the write would miss the row at `paths`.
      _ -> {:ok, 0}
    end
  end

  # `Location.stale_rows/4` for `paths`, in bounded statements: the probe set
  # per 500 paths (a folder op passes every attachment under the folder).
  # Run it in `user`'s tenant transaction.
  defp stale_at(user, vid, filter_key, paths) do
    paths
    |> Enum.uniq()
    |> Enum.chunk_every(500)
    |> Enum.flat_map(&Location.stale_rows(user, vid, filter_key, &1))
  end

  defp repoint_all([], _user, _vid, _keys), do: {:ok, 0}

  defp repoint_all(stale, user, vid, keys) do
    :ok = Engram.Vaults.lock_seq!(vid)

    Enum.reduce_while(stale, {:ok, 0}, fn row, {:ok, n} ->
      case repoint(user, vid, keys, row, Engram.Notes.Location.stale_chain_depth()) do
        :ok -> {:cont, {:ok, n + 1}}
        err -> {:halt, err}
      end
    end)
  end

  defp repoint(_user, _vid, _keys, _stale, 0), do: {:error, :conflict}

  defp repoint(user, vid, {dek, fk} = keys, {row, _stored, shown}, depth) do
    hmac = Crypto.hmac_field(fk, shown)

    holder =
      Repo.one(
        from(a in scoped_live(user, vid),
          where: a.path_hmac == ^hmac and a.id != ^row.id,
          select: struct(a, ^Location.row_fields())
        )
      )

    # The shown slot's own holder may be stale too (a chain of moves): free
    # it first. A holder shown at that slot is another file: refuse.
    freed =
      case holder && Location.stale_of(user, [holder], MapSet.new([hmac])) do
        nil -> :ok
        [] -> {:error, :conflict}
        [next] -> repoint(user, vid, keys, next, depth - 1)
      end

    with :ok <- freed do
      basename = Crypto.hmac_field(fk, Links.basename_key(shown))
      format = RowFormat.lock_one(Attachment, row)
      cols = dek |> path_attrs(format, shown, {hmac, basename}) |> Map.to_list()

      # Fenced on what was read: a writer that moved the row in between wins.
      {n, _} =
        Repo.update_all(
          from(a in Attachment,
            where:
              a.id == ^row.id and is_nil(a.deleted_at) and a.path_hmac == ^row.path_hmac and
                a.folder_ref_id == ^row.folder_ref_id
          ),
          set: cols ++ Rows.attachment_ref(row.folder_ref_id, Keyword.fetch!(cols, :path_nonce))
        )

      if n == 1, do: :ok, else: still_held(user, vid, row)
    end
  end

  # The fence missed: fine if the row no longer holds its old slot (another
  # writer moved or deleted it), a conflict if it still does.
  defp still_held(user, vid, row) do
    held =
      Repo.exists?(
        from(a in scoped_live(user, vid),
          where: a.id == ^row.id and a.path_hmac == ^row.path_hmac
        )
      )

    if held, do: {:error, :conflict}, else: :ok
  end

  defp vault_id(%{id: id}), do: id
  defp vault_id(id), do: id

  @doc false
  def fetch_existing(user, vault_id, path_hmac) do
    Repo.with_tenant(user.id, fn ->
      Repo.one(from(a in scoped_live(user, vault_id), where: a.path_hmac == ^path_hmac))
    end)
    |> unwrap_tenant()
    |> case do
      {:ok, att} -> att
      {:error, _} -> nil
    end
  end

  @doc """
  `fetch_existing/3` for many path HMACs in one query: `%{path_hmac =>
  live row}`, paths with no live row absent.
  """
  @spec fetch_existing_many(map(), Ecto.UUID.t(), [binary()]) :: %{binary() => Attachment.t()}
  def fetch_existing_many(_user, _vault_id, []), do: %{}

  def fetch_existing_many(user, vault_id, path_hmacs) do
    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(
          from(a in scoped_live(user, vault_id), where: a.path_hmac in ^Enum.uniq(path_hmacs))
        )
      end)

    Map.new(rows, &{&1.path_hmac, &1})
  end

  # `dek_version` is the version `commit_row/8` was called with, which the
  # rotation gate has just confirmed is current under the users row lock:
  # the key `content_hash` was made under.
  defp write_row(user, existing, fallback_id, {changeset_attrs, dek_version}, path) do
    changeset_attrs = verify_attrs(changeset_attrs, dek_version)

    Repo.with_tenant(user.id, fn ->
      # Sync backbone: stamp a monotonic seq inside the same tenant txn so the
      # bump and the row write commit atomically. Applies to insert + update.
      # version mirrors notes.version for resurrection parity: an update sets
      # existing.version + 1; an insert leaves the schema default (1) untouched.
      seq = Engram.Vaults.next_seq!(changeset_attrs.vault_id)

      # The folder row (nil at the root) after the vault lock, like every
      # writer: the attachment points at it by id next to its stored path.
      cap = fn -> Engram.Folders.cap(user) end

      with {:ok, folder_ref} <-
             Rows.ensure(user, changeset_attrs.vault_id, Helpers.extract_folder(path), cap: cap) do
        changeset_attrs =
          changeset_attrs
          |> Map.put(:seq, seq)
          |> Map.merge(Map.new(Rows.attachment_ref(folder_ref, changeset_attrs.path_nonce)))
          |> then(fn attrs ->
            case existing do
              %Attachment{version: v} -> Map.put(attrs, :version, v + 1)
              _ -> attrs
            end
          end)

        case existing do
          nil ->
            :ok = evict_counts(user.id)

            %Attachment{id: fallback_id}
            |> Attachment.changeset(changeset_attrs)
            |> Repo.insert()

          att ->
            att
            |> Attachment.changeset(changeset_attrs)
            |> Repo.update()
        end
      end
    end)
    |> unwrap_tenant()
  end

  # Every write states its verify verdict by KEY PRESENCE (spec 2026-12-09
  # section 4): `verified` is `true` unless the build put the key (only a
  # direct complete, with `nil`). Not `attrs[:verified] || true`, which would
  # turn that `nil` into `true` and skip the read-back. An in-place update
  # keeps the row id, so a column default would never reach it: a server
  # write over a pending or failed row must clear the old verdict itself.
  # Every write path hashes v2 (`content_hash/2`) under `dek_version`.
  defp verify_attrs(attrs, dek_version) do
    attrs
    |> Map.put_new(:verified, true)
    |> Map.put_new(:verify_requested_at, nil)
    |> Map.put_new(:verify_reenqueues, 0)
    |> Map.put(:verify_failure, nil)
    |> Map.put(:content_hash_version, 2)
    |> Map.put(:content_hash_key_version, dek_version)
    |> put_key_fp()
  end

  # The key this write's version id and verdict belong to (`key_fp/1`).
  defp put_key_fp(%{storage_key: key} = attrs) when is_binary(key),
    do: Map.put(attrs, :storage_key_fp, key_fp(key))

  defp put_key_fp(attrs), do: attrs

  # T3-audit H1 — txn-scoped advisory lock keyed on (user_id, path_hmac).
  # Postgres `pg_advisory_xact_lock(bigint)` takes a single 64-bit key; we
  # derive it from `:erlang.phash2/2` over the (user_id, path_hmac) tuple.
  # Collisions are tolerable: a hash collision causes an unrelated upload
  # to wait, which is at most a latency cost, not a correctness issue.
  @doc false
  # The per-path commit lock (transaction-scoped). Every row commit takes it
  # first; a staged complete takes it too, so its base capture and
  # supersede are ordered against the seal commit (spec 2026-12-18 section 6).
  def acquire_path_lock(user_id, path_hmac) do
    key = :erlang.phash2({user_id, path_hmac}, 2_147_483_647)
    _ = Repo.query!("SELECT pg_advisory_xact_lock($1)", [key])
    :ok
  end

  @doc """
  Gets an attachment by path. Returns nil for soft-deleted.

  Format v1: `content` is the plaintext, fetched and decrypted here.
  Format v2: `content` is `{:segments, stream}`, the whole file as a lazy
  `segment_stream/4`; nothing is fetched until it is consumed.
  """
  def get_attachment(user, vault, path) do
    with {:ok, %Attachment{} = att} <- get_attachment_meta(user, vault, path) do
      load_content(user, att)
    end
  end

  @doc """
  The live row a path names, its encrypted fields decrypted, WITHOUT its
  bytes: no storage read. Same `{:ok, nil}` for missing or soft-deleted as
  `get_attachment/3`. Lets a caller answer from row metadata alone (a
  conditional GET's 304) before paying for `load_content/2`.
  """
  def get_attachment_meta(user, vault, path) do
    path = PathSanitizer.sanitize(path)
    user = fresh_user(user)

    result =
      with {:ok, filter_key} <- Crypto.dek_filter_key(user) do
        vault_id = vault_id(vault)
        at = Location.at(filter_key, vault_id, path, Location.named?(user.id, vault_id))

        # The row the path names, shown there (`Location`): its own stored
        # path may be the one it had before an uncascaded folder move.
        Repo.with_tenant(user.id, fn ->
          Repo.one(from(a in scoped_live(user, vault), where: ^at))
        end)
        |> unwrap_tenant()
      end

    case result do
      {:error, :no_dek} ->
        {:ok, nil}

      {:ok, %Attachment{} = att} ->
        # Served at the asked path: the row the lookup found is there,
        # whatever its stored path still says (`Location`).
        with {:ok, att} <- Crypto.maybe_decrypt_attachment_fields(att, user),
             do: {:ok, %{att | path: path}}

      other ->
        other
    end
  end

  @doc """
  `att` (from `get_attachment_meta/3`) with its `content` loaded.

  Format v1: `content` is the plaintext, fetched and decrypted here.
  Format v2: `content` is `{:segments, stream}`, the whole file. Its first
  segment is read here, so a missing object or a storage fault is an error
  before any header goes out, as for v1; the rest is read as the stream is
  consumed. `lazy: true` reads nothing here, for a caller that will not
  consume the whole stream (a HEAD, a Range request).
  """
  def load_content(user, %Attachment{} = att, opts \\ []) do
    user = fresh_user(user)

    with :ok <- servable(att) do
      load_servable(user, att, opts)
    end
  end

  @doc "The whole of a loaded `content` (`load_content/3`) as one binary, or its first error."
  @spec collect(binary() | {:segments, Enumerable.t()}) :: {:ok, binary()} | {:error, term()}
  def collect(content) when is_binary(content), do: {:ok, content}

  def collect({:segments, stream}) do
    stream
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, bytes}, {:ok, acc} -> {:cont, {:ok, [acc | bytes]}}
      {:error, _} = error, _acc -> {:halt, error}
    end)
    |> case do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      error -> error
    end
  end

  # Staging measured a read-back at 0.3 to 9.6 s, so a client retries soon.
  @verify_retry_after_s 5

  @doc """
  Seconds a client should wait before retrying a `:verify_pending` answer.
  Both read routes (raw fetch, download targets) send this value.
  """
  @spec verify_retry_after_s() :: 5
  def verify_retry_after_s, do: @verify_retry_after_s

  @doc """
  Whether `att`'s bytes may be served (spec 2026-12-09 section 4): `:ok`,
  `{:error, :verify_pending}` while a direct write's read-back is pending,
  or `{:error, :unverified}` once it failed. Every read route asks this
  before any header or byte goes out.
  """
  @spec servable(
          Attachment.t()
          | %{required(:verified) => boolean() | nil, optional(atom()) => term()}
        ) :: :ok | {:error, :verify_pending | :unverified}
  def servable(%{} = att) do
    case verified_state(att) do
      true -> :ok
      nil -> {:error, :verify_pending}
      false -> {:error, :unverified}
    end
  end

  @doc """
  `att.verified` as every predicate reads it: `true`, `nil` (pending) or
  `false`, except that a row an older release rewrote since
  (`rewritten_by_older_release?/1`) is `true`. Such a release seals on the
  server and knows nothing of the verify columns, so the verdict it left
  belongs to the bytes it replaced (#2902 review, rollback carry-in (b)).
  """
  @spec verified_state(Attachment.t() | map()) :: boolean() | nil
  def verified_state(%{verified: true}), do: true

  def verified_state(%{verified: verified} = att),
    do: if(rewritten_by_older_release?(att), do: true, else: verified)

  @doc """
  The fingerprint `storage_key_fp` stores: the first 8 bytes of SHA-256 of
  `storage_key`, as a signed 64-bit integer.
  """
  @spec key_fp(String.t()) :: integer()
  def key_fp(storage_key) when is_binary(storage_key) do
    <<fp::signed-64, _::binary>> = :crypto.hash(:sha256, storage_key)
    fp
  end

  @doc """
  Whether a release older than the fingerprint column rewrote `att` after
  this release's last write: its `storage_key` no longer matches the
  fingerprint stored with `storage_version_id` and the verify columns
  (rollback carry-ins (a) and (b) of #2896). Rows written before the column
  (fingerprint nil) are not: nothing says they changed.
  """
  @spec rewritten_by_older_release?(Attachment.t() | map()) :: boolean()
  def rewritten_by_older_release?(%{storage_key_fp: fp, storage_key: key})
      when is_integer(fp) and is_binary(key),
      do: fp != key_fp(key)

  def rewritten_by_older_release?(%{}), do: false

  @doc """
  `att.storage_version_id` when it is known to name a version of the row's
  current `storage_key`: written by this release with the same key (rollback
  carry-in (a)). Else nil, and a caller that needs one looks it up once
  (`Engram.Attachments.Direct`).
  """
  @spec pinned_version(Attachment.t() | map()) :: String.t() | nil
  def pinned_version(%{storage_version_id: v, storage_key_fp: fp, storage_key: key})
      when is_binary(v) and is_integer(fp) and is_binary(key),
      do: if(fp == key_fp(key), do: v)

  def pinned_version(%{}), do: nil

  @doc false
  # The columns that pin a row to `version` of `key`.
  def pin_columns(key, version), do: [storage_version_id: version, storage_key_fp: key_fp(key)]

  @doc """
  Pins row `id` to `version` of `key`, unless the row has moved to another
  key since. No seq: nothing a client compares changed. nil (a store without
  versions) unpins it.

  `restored: true` (the object was missing until now) also gives a live row a
  fresh seq in the same transaction, so clients pull it again: a restore cut
  short never leaves one without the other.

  The new fingerprint makes the row's verify columns count again, so in the
  same transaction:
    * a row an older release rewrote (`rewritten_by_older_release?/1`) is
      settled verified, as `Verify.run/1` settles it. It is served already;
      pending would answer 503 until a read-back that never reads it;
    * a row still pending gets a read-back of `version`. Its queued one
      matches on the version it was enqueued for, and finds no row.
  """
  @spec pin_version(map(), String.t(), String.t(), String.t(), String.t() | nil, keyword()) ::
          :ok
  def pin_version(user, vault_id, id, key, version, opts \\ []) do
    row = from(a in scoped(user, vault_id), where: a.id == ^id and a.storage_key == ^key)

    Repo.with_tenant!(user.id, fn ->
      # Vault first, then the row (LOCK ORDER, `Engram.Vaults`).
      if opts[:restored], do: :ok = Engram.Vaults.lock_seq!(vault_id)

      case Repo.one(lock(row, "FOR UPDATE")) do
        nil -> :ok
        att -> pin_locked(att, row, version, opts)
      end
    end)
  end

  defp pin_locked(att, row, version, opts) do
    settled = if rewritten_by_older_release?(att), do: Verify.verdict_set(true, nil), else: []

    bumped =
      if opts[:restored] && is_nil(att.deleted_at),
        do: [seq: Engram.Vaults.next_seq!(att.vault_id), updated_at: DateTime.utc_now(:second)],
        else: []

    set = pin_columns(att.storage_key, version) ++ settled ++ bumped
    {1, _} = Repo.update_all(row, set: set)

    case struct(att, set) do
      %Attachment{verified: nil} = pending -> enqueue_verify(pending)
      _ -> :ok
    end
  end

  defp load_servable(user, att, opts) do
    case att do
      # A row with no storage_key is a broken row, not a legacy shape to be
      # recovered. This used to fall back to `Storage.key/3`, which rebuilt
      # "user/vault/<cleartext path>" at READ time — so a path ended up in the
      # S3 URL, and from there in ExAws's own log line, S3 access logs and
      # bucket listings, none of which any call-site control can reach. Blobs
      # are keyed by a UUID (`Storage.object_key/3`) and read only via the
      # row's storage_key; nothing reconstructs a key from a path any more, and the builder that
      # could is deleted.
      %Attachment{storage_key: nil} ->
        require Logger

        Logger.error(
          "Attachment row has no storage_key",
          Metadata.with_category(:error, :sync, attachment_id: att.id)
        )

        {:error, {:storage, :blob_missing}}

      %Attachment{} ->
        if Format.segmented?(att),
          do: load_segmented(user, att, opts),
          else: load_whole(user, att)
    end
  end

  defp load_segmented(user, att, opts) do
    with {:ok, key} <- unwrap_file_key(user, att),
         {:ok, stream} <- whole_stream(user, att, key, opts[:lazy] == true) do
      {:ok, %{att | content: {:segments, stream}}}
    end
  end

  # Format v1: the whole object, sealed under the DEK.
  defp load_whole(user, att) do
    key = att.storage_key

    case Storage.adapter().get(key) do
      {:ok, ciphertext} ->
        open_whole(att, ciphertext, user)

      {:error, :not_found} ->
        :ok = reconcile_blobs(att)
        blob_missing(att)

      {:error, reason} ->
        require Logger
        # safe_reason/1, not inspect/1. `storage_key` above is redacted by key, but
        # this value is not: `:reason` is absent from RedactFilter's set, and it
        # goes into the message BODY as well, which nothing filters. For legacy
        # `key` comes from the storage_key column, so an
        # ExAws error that echoes the key would print the path.
        reason_str = Metadata.safe_reason(reason)

        Logger.error(
          "attachment storage GET failed: #{reason_str}",
          Metadata.with_category(:error, :sync,
            attachment_id: att.id,
            storage_key: key,
            reason: reason_str
          )
        )

        {:error, {:storage, reason}}
    end
  end

  # Live row with missing blob = storage corruption, not a normal 404.
  # engram-infra alert rules match this literal line.
  defp blob_missing(att) do
    require Logger

    Logger.error(
      "Attachment blob missing for live row",
      Metadata.with_category(:error, :sync,
        attachment_id: att.id,
        storage_key: att.storage_key
      )
    )

    {:error, {:storage, :blob_missing}}
  end

  # The whole of a segmented file (`Format.reader/2`). Unless `lazy`, its
  # first segment is already read (the stream's own first item, never a
  # second GET), so a missing object or a storage fault is an error before
  # any header goes out (410 / 502). A 0-byte file is one empty final
  # segment, opened like any other, so a sealing fault still fails. A v3
  # read is always eager unless `lazy` (then nothing is read or registered
  # until the stream is consumed), and passes the inflate gate.
  defp whole_stream(user, %Attachment{} = att, key, lazy?) do
    segments(user, att, key, Format.whole_slices(stored_object(att)),
      eager: not lazy?,
      lazy: lazy?
    )
  end

  # `Format.reader/2` over row `att`'s current object, its first-segment
  # failure mapped as every read reports it.
  defp segments(user, att, key, slices, opts) do
    object = %{stored_object(att) | version_id: nil}

    case Format.layout(object, key) do
      {:ok, layout} ->
        read = &read_segment(att, layout, key, &1)

        object
        |> Format.reader([slices: slices, read: read, owner: user.id] ++ opts)
        |> first_error(att)

      :error ->
        log_unreadable(att, 0, :segment_corrupt)
        {:error, :decrypt_failed}
    end
  end

  defp first_error({:ok, _} = ok, _att), do: ok
  defp first_error({:error, :read_busy} = busy, _att), do: busy
  defp first_error({:error, {:storage, :not_found}}, att), do: blob_missing(att)
  defp first_error({:error, {:storage, _}} = err, _att), do: err
  defp first_error({:error, _}, _att), do: {:error, :decrypt_failed}

  @doc """
  Plaintext bytes `first..last` (inclusive) of a segmented (v2 or v3)
  attachment: a stream of `{:ok, bytes} | {:error, reason}`, one item per
  segment touched, trimmed to the range. Each segment is fetched with a
  ranged GET and opened only when the stream reaches it, except that a v3
  read opens its first segment here, through the inflate gate, so a Range
  response refuses only before its headers (`{:error, :read_busy}`, or the
  first segment's own error). Consumers stop at the first error, which is
  already logged here.

  The segment count comes from the row, never from the object's size: the
  final-segment flag in the AAD only catches a truncated object if the
  count is authoritative.
  """
  @spec segment_stream(map(), Attachment.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Enumerable.t()}
          | {:error, :decrypt_failed | :read_busy | {:storage, term()} | term()}
  def segment_stream(user, %Attachment{size_bytes: size} = att, first, last)
      when is_integer(first) and is_integer(last) and 0 <= first and first <= last and
             last < size do
    true = Format.segmented?(att)

    with {:ok, key} <- unwrap_file_key(user, att) do
      segments(user, att, key, Format.slices(stored_object(att), first, last), [])
    end
  end

  defp unwrap_file_key(user, att) do
    with {:ok, dek} <- Crypto.get_dek(fresh_user(user)),
         :error <-
           SegmentedCipher.unwrap_key(att.wrapped_file_key, att.file_key_nonce, dek, att.id) do
      {:error, :decrypt_failed}
    end
  end

  # Sealed bytes a verify read-back keeps in flight, whatever the format
  # (spec 2026-12-16 section 6): with one plaintext segment and one zstd
  # window, about 48 MiB per job however far a v3 file compresses.
  @read_back_budget 32 * 1_048_576

  @doc """
  Reads a segmented (v2 or v3) object back from storage, opens every
  segment in order under `file_key`, and returns its v2 plaintext digest
  (32 bytes): the one read-back the chunked route's complete and
  `VerifyAttachment` share. Dispatches once on the object's format
  (`Format.layout/2`).

  `object` names the stored bytes (`stored_object/1`; the chunked route's
  session object has no `:format` and is v2). The count comes from the
  caller's row, never from the object, so a truncated object fails on its
  final segment.

  Streaming: fetch tasks only fetch sealed bytes, at most `:concurrency`
  of them (default 1, fetched in this process) and at most 32 MiB of
  sealed bytes in flight; this process opens, inflates and hashes them in
  order, one plaintext at a time, dropping each before the next.

  Options: `:concurrency` and `:exact` (also fail on any byte past the last
  segment, the reader rule that AAD alone does not enforce; for v3 that is
  the index total), and `:each`, `{acc, fun}`: `fun.(index, plain, acc)` runs
  on every opened segment in order, after it is hashed and before its
  plaintext is dropped, and returns `{:ok, acc}` or `{:error, reason}`
  (which stops the read); the result is then `{:ok, digest, acc}`. The
  staged-upload seal (`Engram.Attachments.Seal`) streams a plaintext
  staging object through it (`Format.plain_layout/1`, an object with
  `plaintext: true` and `storage_opts: [bucket: ...]`), so there is one
  bounded fetch loop.

  `{:error, :segment_corrupt}` when a segment does not open, the v3 index
  does not open, or bytes trail it; `{:error, {:storage, reason}}` when
  storage could not answer.
  """
  @spec read_back_digest(map(), <<_::256>>, keyword()) ::
          {:ok, <<_::256>>}
          | {:ok, <<_::256>>, term()}
          # `term()`: an `:each` callback's own `{:error, reason}` stops the
          # read and is returned as is (the seal's `:hash_mismatch`).
          | {:error, term()}
  def read_back_digest(object, <<_::256>> = file_key, opts \\ []) do
    with {:ok, layout} <- read_back_layout(object, file_key) do
      state = SegmentedCipher.digest_new()
      {acc, each} = Keyword.get(opts, :each, {nil, nil})

      ctx = %{
        object: object,
        layout: layout,
        key: file_key,
        state: state,
        tasks: Keyword.get(opts, :concurrency, 1),
        each: each,
        acc: acc
      }

      with {:ok, ctx} <- digest_from(ctx, 0, :queue.new(), 0),
           :ok <- if(opts[:exact], do: nothing_trailing(object, layout), else: :ok) do
        digest = SegmentedCipher.digest_final(state)
        if each, do: {:ok, digest, ctx.acc}, else: {:ok, digest}
      end
    end
  end

  defp read_back_layout(%{plaintext: true} = object, _file_key),
    do: {:ok, Format.plain_layout(object)}

  defp read_back_layout(object, file_key) do
    case Format.layout(object, file_key) do
      {:ok, layout} -> {:ok, layout}
      :error -> {:error, :segment_corrupt}
    end
  end

  # `next`: the next segment to fetch; `pending`: fetches in flight, in
  # order, as `{index, task, sealed_len}`; `in_flight`: their sealed bytes.
  defp digest_from(%{layout: %{count: count}} = ctx, next, pending, in_flight) do
    {next, pending, in_flight} = start_fetches(ctx, next, pending, in_flight)

    case :queue.out(pending) do
      {:empty, _} when next >= count ->
        {:ok, ctx}

      {{:value, {i, fetch, len}}, pending} ->
        case await_fetch(fetch) |> open_fetched(ctx, i) do
          {:ok, ctx} ->
            digest_from(ctx, next, pending, in_flight - len)

          {:error, _} = err ->
            stop_fetches(pending)
            err
        end
    end
  end

  # Starts fetches while under both bounds; the first always starts.
  defp start_fetches(%{layout: layout} = ctx, next, pending, in_flight) do
    {_offset, len, _plain} =
      if next < layout.count, do: Format.range(layout, next), else: {0, 0, 0}

    room? =
      :queue.is_empty(pending) or
        (:queue.len(pending) < ctx.tasks and in_flight + len <= @read_back_budget)

    if next < layout.count and room? do
      fetch = fetch_sealed(ctx, next)
      start_fetches(ctx, next + 1, :queue.in({next, fetch, len}, pending), in_flight + len)
    else
      {next, pending, in_flight}
    end
  end

  # Concurrency 1 fetches in this process when its turn comes.
  # Holds the object and layout only, never the `:each` accumulator.
  defp fetch_sealed(%{tasks: 1} = ctx, i), do: {:inline, ctx.object, ctx.layout, i}

  defp fetch_sealed(ctx, i),
    do: Task.async(fn -> read_sealed(ctx.object, ctx.layout, i) end)

  defp await_fetch({:inline, object, layout, i}), do: read_sealed(object, layout, i)
  defp await_fetch(%Task{} = task), do: Task.await(task, :infinity)

  defp stop_fetches(pending) do
    for {_i, %Task{} = task, _len} <- :queue.to_list(pending),
        do: _ = Task.shutdown(task, :brutal_kill)

    :ok
  end

  # Opens and hashes one fetched segment, then drops its plaintext before
  # the next: segment binaries are refc, freed only when this process
  # collects, so it collects here rather than when its small heap fills.
  defp open_fetched({:ok, sealed}, ctx, i) do
    case Format.open(ctx.layout, ctx.key, i, sealed) do
      {:ok, plain} ->
        :ok = SegmentedCipher.digest_update(ctx.state, plain)
        result = each_segment(ctx, i, plain)
        :erlang.garbage_collect()
        result

      :error ->
        {:error, :segment_corrupt}
    end
  end

  defp open_fetched({:error, _} = err, _ctx, _i), do: err

  # The `:each` callback, threaded through the fetch loop's context.
  defp each_segment(%{each: nil} = ctx, _i, _plain), do: {:ok, ctx}

  defp each_segment(%{each: fun, acc: acc} = ctx, i, plain) do
    case fun.(i, plain, acc) do
      {:ok, acc} -> {:ok, %{ctx | acc: acc}}
      {:error, _} = err -> err
    end
  end

  @doc """
  The stored-object description `read_back_digest/3` takes, for row `att`:
  pinned to the object version the row recorded (nil reads the current one).
  Built by `Format.stored_object/1`, the only constructor.
  """
  @spec stored_object(Attachment.t()) :: map()
  def stored_object(%Attachment{} = att), do: Format.stored_object(att)

  # Segment `i` of `object`: one ranged GET, opened under `file_key`. The one
  # segment read every download shares. The count comes from the caller,
  # never from the object, so a truncated object fails on its final segment.
  defp open_stored_segment(object, layout, file_key, i) do
    with {:ok, sealed} <- read_sealed(object, layout, i) do
      case Format.open(layout, file_key, i, sealed) do
        {:ok, plain} -> {:ok, plain}
        :error -> {:error, :segment_corrupt}
      end
    end
  end

  defp read_sealed(object, layout, i) do
    {offset, len, _plain} = Format.range(layout, i)
    read_range(object, offset, len)
  end

  defp read_range(object, offset, len) do
    case stored_range(object, offset, len) do
      {:ok, bytes} when byte_size(bytes) == len -> {:ok, bytes}
      # Short: the object ends inside this segment.
      {:ok, _short} -> {:error, :segment_corrupt}
      {:error, :invalid_range} -> {:error, :segment_corrupt}
      {:error, {:http_error, 416, _}} -> {:error, :segment_corrupt}
      {:error, reason} -> {:error, {:storage, reason}}
    end
  end

  # One byte past the last segment (the v3 index total): S3 answers 416 (and
  # a store without range errors an empty body) when nothing trails it.
  # A staged plaintext object lives in another bucket (`storage_opts`, the
  # staging bucket); every row's object is in the attachments bucket.
  defp stored_range(%{storage_opts: [_ | _] = opts} = object, offset, len),
    do: Storage.adapter().get_range(object.storage_key, offset, len, opts)

  defp stored_range(object, offset, len),
    do: Storage.read_range(object.storage_key, object.version_id, offset, len)

  defp nothing_trailing(object, layout) do
    case Storage.read_range(object.storage_key, object.version_id, Format.sealed_end(layout), 1) do
      {:ok, ""} -> :ok
      {:ok, _trailing} -> {:error, :segment_corrupt}
      {:error, {:http_error, 416, _}} -> :ok
      {:error, :invalid_range} -> :ok
      {:error, reason} -> {:error, {:storage, reason}}
    end
  end

  # A download's segment read: the current object (unpinned, as before
  # direct uploads), and a missing one starts the blob reconcile.
  defp read_segment(%Attachment{} = att, layout, key, i) do
    result =
      case open_stored_segment(layout.object, layout, key, i) do
        {:error, {:storage, :not_found}} = err ->
          :ok = reconcile_blobs(att)
          err

        other ->
          other
      end

    case result do
      {:ok, plain} ->
        {:ok, plain}

      {:error, reason} = err ->
        log_unreadable(att, i, reason)
        err
    end
  end

  defp log_unreadable(att, i, reason) do
    require Logger
    # No path and no bytes: the id and segment index locate the damage.
    reason_str = Metadata.safe_reason(reason)

    Logger.error(
      "attachment segment unreadable: #{reason_str}",
      Metadata.with_category(:error, :sync,
        attachment_id: att.id,
        segment: i,
        reason: reason_str
      )
    )
  end

  @doc """
  Soft-deletes an attachment. Idempotent — returns :ok even if already deleted or nonexistent;
  `{:error, reason}` only when the delete could not run (DEK unwrap or tenant transaction failed).

  The blob is NOT deleted here (#2159): the tombstone keeps its `storage_key`
  and `Engram.Workers.AttachmentBlobGC` reaps it after a grace window, so a
  delete that rolls back (or is undone) can never leave a live row without
  bytes.

  `op_id:` stamps the tombstone with that undo id (#609); see
  `Engram.Folders.restore_op/3`.
  """
  @spec delete_attachment(Engram.Accounts.User.t(), map(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def delete_attachment(user, vault, path, opts \\ []) do
    case delete_attachment_reporting(user, vault, path, opts) do
      {:error, _} = err -> err
      _ -> :ok
    end
  end

  @doc """
  `delete_attachment/4`, reporting whether a live attachment was there:
  `:deleted` or `:absent`.
  """
  @spec delete_attachment_reporting(Engram.Accounts.User.t(), map(), String.t(), keyword()) ::
          :deleted | :absent | {:error, term()}
  def delete_attachment_reporting(user, vault, path, opts \\ []) do
    do_delete_attachment(fresh_user(user), vault, path, opts)
  end

  # Soft-deletes one attachment: `:deleted` when a live row transitioned,
  # `:absent` for an absent/already-deleted path, `{:error, reason}` when the
  # delete could not run.
  # Single-delete path only — `batch_delete/3` has its own one-transaction
  # implementation with the same broadcast payload + blob-cleanup contract.
  # opts[:origin_device_id] is stamped into the delete broadcast (#970) so the
  # originating device can drop its own fanout echo.
  defp do_delete_attachment(user, vault, path, opts) do
    path = PathSanitizer.sanitize(path)

    # The row shown at `path` first gets its stored path there (`settle/3`),
    # so its tombstone names the path clients hold.
    with :ok <- Crypto.key_ready(user),
         do: settled(user, vault, [path], fn -> delete_settled(user, vault, path, opts) end)
  end

  defp settle_unchanged(user, vault, path) do
    case settle_count(user, vault, [path]) do
      {:ok, 0} -> :ok
      {:ok, _repointed} -> {:error, :conflict}
      err -> err
    end
  end

  # `fun` (a write at `paths`) in ONE transaction with `settle/3` before it,
  # under the vault's seq gate: a folder moved between the heal and the write
  # cannot leave the write on a row stored elsewhere. `fun`'s result, or the
  # settle's `{:error, :conflict}` (nothing written).
  defp settled(user, vault, paths, fun) do
    SeqGate.with_tenant(user.id, vault_id(vault), fn ->
      # The vault row first (`settle_count/3`'s lock order): no folder moves
      # between the probe and the write. Every one of these writes takes it
      # for its seq anyway.
      :ok = Engram.Vaults.lock_seq!(vault_id(vault))
      with :ok <- settle(user, vault, paths), do: fun.()
    end)
    |> case do
      {:ok, result} -> result
      {:error, _} = err -> err
    end
  end

  defp delete_settled(user, vault, path, opts) do
    now = DateTime.utc_now(:second)

    case Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        path_hmac = Crypto.hmac_field(filter_key, path)

        result =
          SeqGate.with_tenant(user.id, vault.id, fn ->
            live = from(a in scoped_live(user, vault), where: a.path_hmac == ^path_hmac)

            # Unlocked pre-check so an absent path neither bumps the vault seq
            # nor waits on the vault row lock. The lock order (vault, then
            # attachment) stays the same as upsert's; a delete that races in
            # between just makes update_all below match 0 rows.
            if Repo.exists?(live) do
              seq = Engram.Vaults.next_seq!(vault.id)

              {count, ids} =
                Repo.update_all(select(live, [a], a.id),
                  set: [
                    deleted_at: now,
                    updated_at: now,
                    seq: seq,
                    delete_op_id: Keyword.get(opts, :op_id)
                  ]
                )

              if count > 0, do: :ok = evict_counts(user.id)
              :ok = DownloadCopies.drop_attachments(ids)
              {count, seq}
            else
              {0, nil}
            end
          end)
          |> unwrap_tenant()

        # The blob stays for AttachmentBlobGC (#2159).
        status =
          case result do
            {:ok, {count, _seq}} when count > 0 ->
              :deleted

            {:ok, {0, _seq}} ->
              :absent

            {:error, reason} ->
              require Logger

              Logger.warning(
                "delete_attachment: tenant lookup failed",
                Metadata.with_category(:warning, :sync, reason: Metadata.safe_reason(reason))
              )

              {:error, reason}
          end

        # Real-time notification — only when a live row actually transitioned to
        # deleted (idempotent no-op deletes of an absent/already-deleted path
        # don't emit a spurious delete). path/vault are known; mime/size/mtime
        # are gone post-delete, so only the discriminators the plugin needs to
        # trash are sent.
        _ =
          if status == :deleted do
            {:ok, {_count, seq}} = result
            broadcast_delete(user.id, vault.id, path, seq, opts)
          end

        status

      {:error, :no_dek} ->
        # No DEK = no attachments to delete; mirror get_attachment's defensive empty.
        :absent

      # DEK unwrap failed (KMS outage, unrecognised blob). Nothing was deleted.
      {:error, _} = err ->
        err
    end
  end

  defp delete_external(storage_key) when is_binary(storage_key) do
    case Storage.adapter().delete(storage_key) do
      :ok ->
        :ok

      {:error, reason} ->
        require Logger

        Logger.warning(
          "Failed to delete blob (row already soft-deleted)",
          Metadata.with_category(:warning, :sync,
            storage_key: storage_key,
            reason: Metadata.safe_reason(reason)
          )
        )

        :ok
    end
  end

  @doc """
  Moves/renames an attachment by path. One transaction under the per-vault seq:
  repoint the live row (id stable, path re-encrypted under its unchanged
  id-AAD, storage_key + blob untouched) and insert a soft-deleted tombstone at
  the old path so poll/cursor clients converge (trash old, write new). Mirrors
  `Engram.Notes.rename_folder/4`'s tombstone discipline (#614).
  """
  @spec move_attachment(map(), map(), String.t(), String.t()) ::
          {:ok, Attachment.t()}
          | {:error, :conflict | :not_found | :feature_not_available | term()}
  def move_attachment(user, vault, old_path, new_path) do
    # `attachments_enabled` is gated HERE, not in the caller. REST
    # (`AttachmentsController.rename/2`) and MCP (the `move_attachment` tool)
    # both land on this function; while the check lived in the controller, only
    # REST was refused. Same class as the MCP search-cap bypass — see
    # `docs/context/mcp-bypasses-path-shaped-plugs.md`. It runs ahead of the
    # lookup so a revoked plan cannot be probed for which paths exist.
    #
    # The gate is on THIS function and not on `do_move_attachment/4`, which is
    # also the per-item step of `rename_folder/4`. That cascade is server
    # -internal: `Folders.rename/4` runs it after `Notes.rename_folder/4` on
    # every folder rename. Gating the shared mover refused the attachment leg
    # and rolled the whole folder rename back, so a revoked attachments grant
    # read as "you cannot rename a folder". Gate the user-initiated entry
    # points (`move_attachment/4`, `batch_move/4`); leave the cascade alone.
    with :ok <- Billing.check_feature(user, :attachments_enabled),
         :ok <- check_move_target(old_path, new_path) do
      do_move_attachment(user, vault, old_path, new_path)
    end
  end

  # The executable blocklist on user moves: a rename is a write of the new
  # path, so notes.txt -> evil.exe must meet the same gate as an upload.
  # Folder renames (`rename_folder/4`) keep every basename and so cannot
  # change an extension; they stay ungated, like the plan gate above.
  # The path rules (`PathSanitizer.check/1`) too: a move writes a path.
  # A note's path is refused as for an upload (`note_path_gate/1`), except a
  # move of a row onto itself, which writes nothing.
  defp check_move_target(old_path, new_path) do
    clean = PathSanitizer.sanitize(new_path)

    with :ok <- PathSanitizer.check(clean),
         :ok <- MimeWhitelist.check(nil, clean) do
      if clean == PathSanitizer.sanitize(old_path), do: :ok, else: note_path_gate(clean)
    end
  end

  defp do_move_attachment(user, vault, old_path, new_path) do
    old_path = PathSanitizer.sanitize(old_path)
    new_path = PathSanitizer.sanitize(new_path)

    # Before the transaction: creating or loading the DEK can call KMS.
    with {:ok, user} <- Crypto.ensure_dek_loaded(user) do
      settled(user, vault, [old_path, new_path], fn ->
        move_settled(user, vault, old_path, new_path)
      end)
    end
  end

  defp move_settled(user, vault, old_path, new_path) do
    now = DateTime.utc_now(:second)

    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      old_hmac = Crypto.hmac_field(filter_key, old_path)
      new_hmac = Crypto.hmac_field(filter_key, new_path)
      old_basename_hmac = Crypto.hmac_field(filter_key, Links.basename_key(old_path))
      new_basename_hmac = Crypto.hmac_field(filter_key, Links.basename_key(new_path))

      # Errors are returned, never `Repo.rollback`: nothing is written before
      # a refusal, and a rollback here would poison an enclosing transaction
      # (an MCP tool call, the folder-rename cascade) instead of reporting.
      SeqGate.with_tenant(user.id, vault.id, fn ->
        live = Repo.one(live_by_hmac_query(user, vault, old_hmac))

        cond do
          is_nil(live) ->
            {:error, :not_found}

          old_path == new_path ->
            Crypto.maybe_decrypt_attachment_fields(live, user)

          Repo.one(live_by_hmac_query(user, vault, new_hmac)) ->
            {:error, :conflict}

          true ->
            # Both writes share ONE seq inside ONE transaction (#614): a cursor
            # pull must never see the repoint at seq S, advance past S, and miss
            # the tombstone also at S.
            seq = Engram.Vaults.next_seq!(vault.id)
            folder_ref = Rows.ensure!(user, vault.id, Helpers.extract_folder(new_path))

            # Repoint the live row: re-encrypt path under the SAME id-AAD (id is
            # unchanged, so the AAD bind is unchanged), recompute path_hmac, bump
            # updated_at + seq. storage_key + blob untouched.
            format = RowFormat.lock_one(Attachment, live)

            path_cols =
              dek
              |> path_attrs(format, new_path, {new_hmac, new_basename_hmac})
              |> Map.to_list()

            %{path_ciphertext: path_ct, path_nonce: path_n} = Map.new(path_cols)

            {1, _} =
              from(a in Attachment, where: a.id == ^live.id)
              |> Repo.update_all(
                set:
                  path_cols ++
                    [updated_at: now, seq: seq] ++
                    Rows.attachment_ref(folder_ref, path_n)
              )

            # Insert the old-path tombstone (fresh uuid, path encrypted under
            # ITS OWN id-AAD). Sole purpose: surface {old_path, deleted: true}
            # in the change feed so clients trash the old path.
            :ok = evict_counts(user.id)

            Repo.insert!(
              tombstone_changeset(
                user,
                vault,
                dek,
                old_path,
                {old_hmac, old_basename_hmac},
                live,
                seq,
                now
              )
            )

            {:ok,
             %{
               live
               | path: new_path,
                 path_ciphertext: path_ct,
                 path_nonce: path_n,
                 path_hmac: new_hmac,
                 basename_hmac: new_basename_hmac,
                 updated_at: now,
                 seq: seq
             }}
        end
      end)
      |> unwrap_tenant()
      |> case do
        {:ok, %Attachment{} = att} ->
          _ =
            if old_path != new_path do
              broadcast_attachment(user.id, vault.id, "delete", old_path, att)
              broadcast_attachment(user.id, vault.id, "upsert", new_path, att)

              # #648/#1231 — rewrite referring notes' ![[...]]/[[...]] targets.
              _ =
                Enqueue.enqueue(
                  Engram.Workers.RewriteNoteLinks.new_for(
                    user.id,
                    vault.id,
                    :attachment,
                    att.id,
                    Base.encode64(old_hmac),
                    Base.encode64(old_basename_hmac),
                    seq: att.seq
                  ),
                  "rewrite_note_links"
                )
            end

          {:ok, att}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp live_by_hmac_query(user, vault, hmac) do
    from(a in scoped_live(user, vault), where: a.path_hmac == ^hmac)
  end

  # Soft-deleted full-row insert at the vacated path. storage_key=nil (no blob),
  # content_hash and the content-format columns carried from the live row (the
  # changeset requires the live row's format to be complete; the values are
  # irrelevant, the row is deleted and never decrypted). Path encrypted under
  # the tombstone's OWN id-AAD so reads of the (never-served) row stay
  # AAD-consistent.
  defp tombstone_changeset(
         user,
         vault,
         dek,
         old_path,
         {old_hmac, old_basename_hmac},
         live,
         seq,
         now
       ) do
    tomb_id = Ecto.UUID.generate()

    Attachment.changeset(
      %Attachment{id: tomb_id},
      path_attrs(dek, RowFormat.fresh(tomb_id), old_path, {old_hmac, old_basename_hmac})
      |> Map.merge(%{
        content_hash: live.content_hash,
        content_hash_version: live.content_hash_version,
        content_hash_key_version: live.content_hash_key_version,
        mime_type: live.mime_type,
        size_bytes: live.size_bytes,
        mtime: Engram.FileTime.mtime(live),
        user_id: user.id,
        vault_id: vault.id,
        storage_key: nil,
        deleted_at: now,
        seq: seq,
        version: 1,
        dek_version: Crypto.row_version_aad_bound()
      })
      |> Map.merge(content_format(live))
    )
  end

  # The columns that say how a row's content is sealed, for a row copied
  # from `att` (`Format.content_columns/1`; raises on a format this release
  # does not know, so the copy rolls back instead of writing v1 state).
  defp content_format(%Attachment{} = att), do: Format.content_columns(att)

  @doc """
  Moves each attachment into `target_folder` (\"\" = root). All-or-nothing: any
  conflict/not_found rolls back every prior move's DB write.

  Each moved item's `note_changed` delete+upsert pair fires once, after the
  move commits (`Repo.after_commit/1`), and never on a rollback. Inside a
  folder rename or batch move (`Engram.Folders`) the pairs go out after that
  op's `folder_changed`.
  """
  @spec batch_move(map(), map(), [String.t()], String.t()) ::
          {:ok, %{moved: non_neg_integer()}} | {:error, {atom(), String.t()} | term()}
  def batch_move(_user, _vault, [], _target_folder), do: {:ok, %{moved: 0}}

  def batch_move(user, vault, paths, target_folder)
      when is_list(paths) and is_binary(target_folder) do
    # Each new path is sanitized again in do_move_attachment/4; this is for the
    # 422, so `..` is refused instead of silently landing in the vault root.
    case PathSanitizer.sanitize_target(target_folder) do
      {:ok, target_folder} -> do_batch_move(user, vault, paths, target_folder)
      {:error, _} = err -> err
    end
  end

  defp do_batch_move(user, vault, paths, target_folder) do
    pairs =
      Enum.map(paths, fn old_path ->
        base = Path.basename(old_path)
        new_path = if target_folder == "", do: base, else: Path.join(target_folder, base)
        {old_path, new_path}
      end)

    # User-initiated, so it carries its own gate — `move_pairs/4` runs the
    # UNGATED mover (see `move_attachment/4`) because `rename_folder/4` shares it.
    with :ok <- Billing.check_feature(user, :attachments_enabled),
         :ok <- Enum.find_value(pairs, :ok, &blocked_target/1),
         # Sources and targets at their shown paths first (`settle/3`).
         :ok <- settle(user, vault, Enum.flat_map(pairs, &Tuple.to_list/1)) do
      # This surface tags conflict/not_found with the offending path so the REST
      # controller can name it in the 409/404 body (`{:conflict, path}`).
      case move_pairs(user, vault, pairs, &tag_move_error/2) do
        {:ok, count} -> {:ok, %{moved: count}}
        {:error, _} = err -> err
      end
    end
  end

  # Shared mover for every "relocate these [{old, new}] pairs atomically"
  # caller (`batch_move/4` + the folder-rename cascade). Set-based (#2159):
  # it was one `do_move_attachment/4` per pair, ~10 statements each, inside
  # one transaction, and a 7,440-attachment folder rename hit the 15 s
  # checkout kill. Now: one read of the sources, one of the targets, one seq
  # block, one VALUES UPDATE per 500 repoints, one insert_all per 500
  # tombstones, one insert_all per 2,000 link-rewrite jobs.
  #
  # Same contract as the per-item loop: all-or-nothing, and the #614 rule
  # that each repoint and its old-path tombstone share ONE seq (distinct
  # items get distinct seqs). A target held by ANY live row is a conflict,
  # including a row that is itself moving in this batch: one UPDATE cannot
  # order a chain of moves past the live-path unique index. So is a path that
  # differs only by case from one the batch leaves (`Engram.MoveClash`).
  # `on_error.(reason,
  # old_path)` shapes the error so each surface keeps its own contract (bare
  # `:conflict` for folder rename, `{:conflict, path}` for `batch_move`).
  # Returns `{:ok, count}` | `{:error, _}`.
  #
  # `missing:` is what a source that is no longer live means. `:refuse` (a
  # user's explicit `batch_move/4`) fails the batch, as before. `:skip` (the
  # folder-rename cascade, whose pairs were scanned BEFORE its transaction,
  # #2159) drops it and logs how many: a file deleted or moved by a syncing
  # client in that window must not fail the whole folder rename.
  defp move_pairs(user, vault, pairs, on_error, missing \\ :refuse)

  defp move_pairs(_user, _vault, [], _on_error, _missing), do: {:ok, 0}

  defp move_pairs(user, vault, pairs, on_error, missing) do
    user = fresh_user(user)

    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      items = move_items(pairs, filter_key)

      Repo.with_tenant(user.id, fn ->
        # Vault first, then the source rows (LOCK ORDER, `Engram.Vaults`).
        :ok = Engram.Vaults.lock_seq!(vault.id)

        with {:ok, live, items} <- move_sources(user, vault, items, on_error, missing),
             moving = Enum.reject(items, &(&1.old_path == &1.new_path)),
             :ok <- move_targets_free(user, vault, moving, on_error) do
          moved = apply_moves(user, vault, {dek, filter_key}, moving, live)
          {:ok, {length(items), moved}}
        end
      end)
      |> unwrap_tenant()
      |> case do
        {:ok, {count, moved}} ->
          # After the commit, like the notes leg: inside a folder rename this
          # lands after that op's `folder_changed`, so a client sees the folder
          # move before its files (#2523). With no enclosing transaction it
          # runs at once.
          :ok =
            Repo.after_commit(fn ->
              Enum.each(moved, fn {item, att} ->
                broadcast_attachment(user.id, vault.id, "delete", item.old_path, att)
                broadcast_attachment(user.id, vault.id, "upsert", item.new_path, att)
              end)
            end)

          {:ok, count}

        {:error, _} = err ->
          err
      end
    end
  end

  defp move_items(pairs, filter_key) do
    Enum.map(pairs, fn {old_path, new_path} ->
      old_path = PathSanitizer.sanitize(old_path)
      new_path = PathSanitizer.sanitize(new_path)

      %{
        old_path: old_path,
        new_path: new_path,
        old_hmac: Crypto.hmac_field(filter_key, old_path),
        new_hmac: Crypto.hmac_field(filter_key, new_path),
        old_basename_hmac: Crypto.hmac_field(filter_key, Links.basename_key(old_path)),
        new_basename_hmac: Crypto.hmac_field(filter_key, Links.basename_key(new_path))
      }
    end)
  end

  @doc """
  `move_folder_pairs/3`'s target check alone, read-only and unlocked: `:ok`, or
  the `{:error, :conflict}` the move would return. A folder op runs it before
  it claims index paths, so a refusal it can know up front claims nothing; the
  move re-checks under its lock.
  """
  @spec check_move_targets(map(), map(), [{String.t(), String.t()}]) :: :ok | {:error, term()}
  def check_move_targets(_user, _vault, []), do: :ok

  def check_move_targets(user, vault, pairs) do
    user = fresh_user(user)

    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      moving = pairs |> move_items(filter_key) |> Enum.reject(&(&1.old_path == &1.new_path))

      Repo.with_tenant!(user.id, fn ->
        move_targets_free(user, vault, moving, fn reason, _old_path -> reason end)
      end)
    end
  end

  # Resolves each source to its live row. A source that is gone refuses the
  # batch (`:refuse`) or is dropped and counted (`:skip`).
  defp move_sources(user, vault, items, on_error, missing) do
    # FOR UPDATE: a delete committing between this read and the UPDATE would
    # make the UPDATE match one row fewer; locked, it waits for this commit.
    # The caller already holds the vault lock, so the order is vault, rows.
    live =
      from(a in scoped_live(user, vault),
        where: a.path_hmac in ^Enum.map(items, & &1.old_hmac),
        lock: "FOR UPDATE"
      )
      |> Repo.all()
      |> Map.new(&{&1.path_hmac, &1})

    {present, gone} = Enum.split_with(items, &Map.has_key?(live, &1.old_hmac))

    case {gone, missing} do
      {[], _} ->
        {:ok, live, present}

      {[item | _], :refuse} ->
        {:error, on_error.(:not_found, item.old_path)}

      {gone, :skip} ->
        require Logger

        Logger.warning(
          "folder rename: attachments skipped, deleted or moved after the scan",
          Metadata.with_category(:warning, :sync,
            user_id: user.id,
            vault_id: vault.id,
            total_count: length(gone)
          )
        )

        {:ok, live, present}
    end
  end

  defp move_targets_free(_user, _vault, [], _on_error), do: :ok

  defp move_targets_free(user, vault, moving, on_error) do
    new_hmacs = Enum.map(moving, & &1.new_hmac)

    held =
      from(a in scoped_live(user, vault), where: a.path_hmac in ^new_hmacs, select: a.path_hmac)
      |> Repo.all()
      |> MapSet.new()

    # Two pairs landing on one path conflict with each other too.
    {dupes, _} =
      Enum.reduce(new_hmacs, {MapSet.new(), MapSet.new()}, fn h, {d, seen} ->
        if MapSet.member?(seen, h), do: {MapSet.put(d, h), seen}, else: {d, MapSet.put(seen, h)}
      end)

    clash =
      MoveClash.find(
        Enum.map(moving, &{&1.new_path, &1.old_path}),
        Enum.map(moving, &{&1.old_path, &1.new_path, &1.old_path})
      )

    case Enum.find(
           moving,
           &(MapSet.member?(held, &1.new_hmac) or MapSet.member?(dupes, &1.new_hmac) or
               &1.old_path == clash)
         ) do
      nil -> :ok
      item -> {:error, on_error.(:conflict, item.old_path)}
    end
  end

  # Returns `[{item, updated_attachment}]` for the broadcasts.
  defp apply_moves(_user, _vault, _keys, [], _live), do: []

  defp apply_moves(user, vault, {dek, _filter_key}, moving, live) do
    now = DateTime.utc_now(:second)
    n = length(moving)
    last_seq = Engram.Vaults.next_seq_block!(vault.id, n)

    # One folder row per distinct destination folder, after the vault lock.
    refs =
      Rows.ensure_all!(user, vault.id, Enum.map(moving, &Helpers.extract_folder(&1.new_path)))

    formats = RowFormat.lock(Attachment, Map.values(live))

    moved =
      moving
      |> Enum.with_index(last_seq - n + 1)
      |> Enum.map(fn {item, seq} ->
        att = Map.fetch!(live, item.old_hmac)

        path_cols =
          dek
          |> path_attrs(formats[att.id], item.new_path, {item.new_hmac, item.new_basename_hmac})
          |> Map.to_list()

        cols =
          path_cols ++
            Rows.attachment_ref(
              Map.fetch!(refs, Helpers.extract_folder(item.new_path)),
              Keyword.fetch!(path_cols, :path_nonce)
            )

        {item, seq, cols, struct(%{att | path: item.new_path, updated_at: now, seq: seq}, cols)}
      end)

    ^n =
      BulkUpdate.move!(Enum.map(moved, fn {_i, seq, cols, att} -> {att.id, seq, cols} end), now)

    :ok = evict_counts(user.id)

    moved
    |> Enum.map(fn {item, seq, _cols, _att} ->
      tombstone_row(user, vault, dek, item, Map.fetch!(live, item.old_hmac), seq, now)
    end)
    |> Enum.chunk_every(BulkUpdate.chunk_size())
    |> Enum.each(&Repo.insert_all(Attachment, &1))

    # #648/#1231: rewrite referring notes' ![[...]]/[[...]] targets. In this
    # transaction, so the jobs roll back with the moves. One chain for the
    # whole move (#2523 S5), grouped by linking note: a note embedding N moved
    # attachments is written once, not N times.
    moved
    |> Enum.map(fn {item, _seq, _cols, att} ->
      {att.id, item.old_hmac, item.old_basename_hmac}
    end)
    |> queue_link_rewrites(user, vault,
      seq: moved |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> nil end)
    )

    Enum.map(moved, fn {item, _seq, _cols, att} -> {item, att} end)
  end

  @doc """
  Queues the embed rewrites of a folder moved WITHOUT a cascade
  (`Engram.Folders`, the attachment write stop): the attachments at
  `old_paths` stay put, so their stored path hashes are still the old ones,
  and one chain recovers each old path from `folder_move`
  (`RewriteNoteLinks.folder_move_args/3`). One read on the live path index
  for the whole folder. Call it in the move's transaction, so the jobs roll
  back with it.
  """
  @spec queue_uncascaded_rewrites(map(), map(), [String.t()], map()) :: :ok
  def queue_uncascaded_rewrites(_user, _vault, [], _folder_move), do: :ok

  def queue_uncascaded_rewrites(user, vault, old_paths, folder_move) do
    fk = Crypto.filter_key!(user)
    by_hmac = Map.new(old_paths, &{Crypto.hmac_field(fk, &1), &1})

    Repo.with_tenant!(user.id, fn ->
      from(a in scoped_live(user, vault),
        where: a.path_hmac in ^Map.keys(by_hmac),
        select: {a.id, a.path_hmac}
      )
      |> Repo.all()
      |> Enum.map(fn {id, hmac} ->
        {id, hmac, Crypto.hmac_field(fk, Links.basename_key(by_hmac[hmac]))}
      end)
      |> queue_link_rewrites(user, vault,
        folder_move: folder_move,
        seq: Engram.Vaults.raw_current_seq(vault.id)
      )
    end)
  end

  # #648/#1231: one rewrite chain (`RewriteNoteLinks.new_for_folder/4`) for
  # moved attachments `[{id, old_path_hmac, old_basename_hmac}]`.
  defp queue_link_rewrites([], _user, _vault, _opts), do: :ok

  defp queue_link_rewrites(entries, user, vault, opts) do
    entries
    |> Enum.map(fn {id, path_hmac, basename_hmac} ->
      {:attachment, id, Base.encode64(path_hmac), Base.encode64(basename_hmac)}
    end)
    |> then(&Engram.Workers.RewriteNoteLinks.new_for_folder(user.id, vault.id, &1, opts))
    |> Engram.Jobs.insert_chunked()

    :ok
  end

  # `tombstone_changeset/8` as an insert_all row.
  defp tombstone_row(user, vault, dek, item, live, seq, now) do
    user
    |> tombstone_changeset(
      vault,
      dek,
      item.old_path,
      {item.old_hmac, item.old_basename_hmac},
      live,
      seq,
      now
    )
    |> Ecto.Changeset.apply_action!(:insert)
    |> Map.take(Attachment.__schema__(:fields))
    |> Map.drop([:path, :content])
    |> Map.merge(%{created_at: now, updated_at: now})
  end

  # nil when the pair's target passes the move gates (`Enum.find_value/3`).
  # A batch keeps basenames, so this refuses only a file stored while the
  # bypass was on, or at a note's path before `note_path_gate/1`; refused
  # all-or-nothing, like the rest of the batch.
  defp blocked_target({old_path, new_path}) do
    case check_move_target(old_path, new_path) do
      :ok -> nil
      err -> err
    end
  end

  # `batch_move/4`'s error shape: tag the offending path onto conflict/not_found,
  # pass any other reason through unchanged.
  defp tag_move_error(:conflict, old_path), do: {:conflict, old_path}
  defp tag_move_error(:not_found, old_path), do: {:not_found, old_path}
  defp tag_move_error(reason, _old_path), do: reason

  @doc """
  Cascades a folder rename across attachments: every live attachment whose path
  sits under `old_folder` moves to the mirrored path under `new_folder`,
  preserving nested structure. Per-item reuse of `move_attachment/4` (each item's
  repoint + old-path tombstone share one seq in one txn — the #614 discipline).
  All-or-nothing: a conflict/error on any item rolls back every prior DB write in
  the batch. Broadcasts already emitted self-heal on the next pull (same caveat as
  `batch_move/4`). Returns `{:ok, count}` (0 = no attachments, idempotent).
  """
  @spec rename_folder(Engram.Accounts.User.t(), map(), String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def rename_folder(user, vault, old_folder, new_folder) do
    with {:ok, pairs} <- folder_rename_pairs(user, vault, old_folder, new_folder),
         do: move_folder_pairs(user, vault, pairs)
  end

  @doc """
  The `[{old_path, new_path}]` moves a rename of `old_folder` to
  `new_folder` implies, from one decrypt scan. Split from `rename_folder/4`
  so `Engram.Folders` can run the scan BEFORE its transaction opens (#2159).
  """
  @spec folder_rename_pairs(map(), map(), String.t(), String.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def folder_rename_pairs(user, vault, old_folder, new_folder) do
    with {:ok, pairs, _keyed?} <- folder_rename_plan(user, vault, old_folder, new_folder),
         do: {:ok, pairs}
  end

  @doc """
  `folder_rename_pairs/4` plus whether every attachment under the folder is
  keyed (`name_key` set), so a rename may leave them in place
  (`Engram.Attachments.WriteStop`).
  """
  @spec folder_rename_plan(map(), map(), String.t(), String.t()) ::
          {:ok, [{String.t(), String.t()}], boolean()} | {:error, term()}
  def folder_rename_plan(user, vault, old_folder, new_folder) do
    old_folder = String.trim_trailing(old_folder, "/")
    new_folder = String.trim_trailing(new_folder, "/")
    old_len = String.length(old_folder)

    with {:ok, %{metas: metas, keyed?: keyed?}} <- scan_under(user, vault, [old_folder]),
         # The scan names rows where they are shown; the cascade moves them
         # by stored key (`settle/3`). Before the rename's transaction, so its
         # own folder move cannot make them look stale.
         :ok <- settle(user, vault, Enum.map(metas, & &1.path)) do
      {:ok,
       Enum.map(metas, fn %{path: old_path} ->
         {old_path, new_folder <> String.slice(old_path, old_len..-1//1)}
       end), keyed?}
    end
  end

  @doc """
  Atomically relocates a pre-built `[{old_path, new_path}]` list of attachment
  moves under ONE transaction. The folder-rename entry point for callers that
  have already scanned + filtered the vault (`rename_folder/4` for a single
  folder; `Engram.Folders` for a multi-folder batch — so the coordinator scans
  attachments ONCE and partitions across the N folder pairs rather than
  re-scanning per folder).

  Keeps BARE atoms (Bug 1) to match Notes.rename_folder/4's contract — the
  coordinator + REST + MCP callers match bare {:error, :conflict} /
  {:error, :not_found}; a tagged tuple here CaseClauseError'd → 500. So the shared
  `move_pairs/5` loop passes the raw reason through unchanged. A source that
  is no longer live (deleted or moved after the caller's scan) is skipped and
  logged, not a failure (#2159). Returns `{:ok, count}` of rows moved (0 = no
  pairs, idempotent).
  """
  @spec move_folder_pairs(map(), map(), [{String.t(), String.t()}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def move_folder_pairs(user, vault, pairs) do
    move_pairs(user, vault, pairs, fn reason, _old_path -> reason end, :skip)
  end

  @doc """
  Cascades a folder delete across attachments: soft-deletes every live attachment
  whose path sits under `folder` (incl. nested). Reuses `batch_delete/3` so each
  delete broadcasts (its blob is left for `AttachmentBlobGC`). Returns `{:ok, count}` (0 =
  no attachments, idempotent).

  Seq note (DRY-by-design, diverges from a literal "one transaction under one
  seq"): `batch_delete/3` allocates a contiguous per-row seq block (each row
  gets its OWN seq) rather than a single batch-wide `seq`. Per-row seq is SAFE
  for deletes — the soft-deleted row itself is the change signal, so the #614
  same-seq cursor-skip concern (a moved row + its same-seq tombstone) simply does
  not arise (delete has no tombstone). Cross-table + cross-item atomicity is
  NOT provided (#2159): each chunk commits on its own, so a mid-loop failure
  keeps the chunks before it and a retry finishes the rest. Reusing `batch_delete/3` keeps
  one delete path instead of a bespoke single-seq `update_all`.
  """
  # Cheap request-size guard (chunk-stamping and the legacy feed it protected
  # are gone; no bulk consumer exceeds this). Defined once, above every use:
  # Elixir reads module attributes at their point of use, so a second
  # definition would silently give the chunker and the batch_delete guard
  # different limits.
  @max_batch_entries Batch.folder_delete()
  @max_batch_request Batch.batch_request_max()

  @spec delete_folder(Engram.Accounts.User.t(), map(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def delete_folder(user, vault, folder) do
    with {:ok, %{paths: paths}} <- scan_folder_paths(user, vault, folder) do
      delete_scanned_paths(user, vault, paths)
    end
  end

  @doc """
  Live attachment paths under `folder`, plus how many rows could NOT be read.

  Returns `%{paths: [...], undecryptable: n}` from ONE scan, so the
  folder-delete guard can count and then delete the same rows.

  `undecryptable` counts the candidate rows that would not decrypt (`scan_under/4`
  says which rows are candidates). A row whose path fails to decrypt has no
  readable path, so there is no way to tell whether it lives here: it is
  unknown, not absent, and reporting the count lets the caller decide. A row the
  folder reference vouches for as living elsewhere is not a candidate. An
  earlier revision refused outright whenever any row in the vault was
  unreadable, which bricked EVERY folder delete (including `recursive: true`)
  over one corrupt row somewhere else entirely.
  """
  @spec scan_folder_paths(map(), map(), String.t()) ::
          {:ok, %{paths: [String.t()], undecryptable: non_neg_integer()}} | {:error, term()}
  def scan_folder_paths(user, vault, folder) do
    with {:ok, %{metas: metas, unreadable: unreadable}} <- scan_under(user, vault, [folder]) do
      {:ok, %{paths: Enum.map(metas, & &1.path), undecryptable: unreadable}}
    end
  end

  @doc """
  Rows per transaction in a folder delete cascade (#2159), for both the
  attachment and the notes legs. Capped at `batch_delete/3`'s limit;
  `:folder_delete_chunk` lowers it (tests).
  """
  @spec delete_chunk_size() :: pos_integer()
  def delete_chunk_size,
    do:
      min(
        Application.get_env(:engram, :folder_delete_chunk, @max_batch_entries),
        @max_batch_entries
      )

  @doc """
  Soft-deletes the paths produced by `scan_folder_paths/3`, in sorted order,
  one `batch_delete/3` transaction per `delete_chunk_size/0` chunk. Each
  chunk commits on its own (#2159): a failure keeps the chunks before it,
  and a retry rescans and deletes the rest. Returns the count.
  """
  # No error branch: `batch_delete/3` is hard-matched below, so this either
  # returns a count or raises.
  @spec delete_scanned_paths(map(), map(), [String.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def delete_scanned_paths(user, vault, paths, opts \\ []) do
    paths
    |> Enum.sort()
    |> Enum.chunk_every(delete_chunk_size())
    |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, acc} ->
      # A stale row that cannot be healed (`settle/3`) stops here with a
      # retryable conflict; the chunks before it stay deleted and a retry
      # finishes the rest, as after any mid-loop failure.
      case batch_delete(user, vault, chunk, opts) do
        {:ok, %{deleted: n}} -> {:cont, {:ok, acc + n}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc """
  Soft-deletes each attachment by path. Idempotent. `:deleted` counts paths that
  actually held a live row (absent/already-deleted paths don't count).

  ONE transaction for the whole batch (was one per path): resolve every
  path_hmac up front, allocate a contiguous per-row seq block from the vault
  counter, soft-delete via a single VALUES-join UPDATE, then run the
  post-commit side effects: the same per-path `note_changed` delete broadcast
  `do_delete_attachment/4` emits (payload shape identical; batch calls carry
  no origin device, same as before). Blobs stay for
  `Engram.Workers.AttachmentBlobGC` (#2159).

  Capped at `Engram.Batch.batch_request_max/0` paths per batch
  (`{:error, :batch_too_large}` above that).
  `op_id:` stamps every row it deletes with that undo id (#609).
  """
  @spec batch_delete(map(), map(), [String.t()], keyword()) ::
          {:ok, %{deleted: non_neg_integer()}} | {:error, :batch_too_large}
  def batch_delete(user, vault, paths, opts \\ [])

  def batch_delete(_user, _vault, [], _opts), do: {:ok, %{deleted: 0}}

  def batch_delete(_user, _vault, paths, _opts)
      when is_list(paths) and length(paths) > @max_batch_request,
      do: {:error, :batch_too_large}

  def batch_delete(user, vault, paths, opts) when is_list(paths) do
    user = fresh_user(user)

    case Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        sanitized = paths |> Enum.map(&PathSanitizer.sanitize/1) |> Enum.uniq()
        # A row shown at one of `paths` first gets its stored path there
        # (`settle/3`); one that cannot be fails the batch, never a wrong row.
        settled(user, vault, sanitized, fn ->
          delete_batch(user, vault, filter_key, sanitized, opts)
        end)

      {:error, :no_dek} ->
        # No DEK = no attachments to delete; mirror do_delete_attachment.
        {:ok, %{deleted: 0}}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Which of a client's local files the vault already holds byte-identical, so
  a sync can skip downloading them. `items` pairs each path
  with the file's unkeyed `SegmentedCipher.plaintext_digest/1` (32 raw bytes);
  the server applies the user's content-hash key (`content_hash/2`) and
  compares with the live row. Returns `[%{path, content_hash}]` for the
  matches, in input order (last pair wins for a repeated path).

  Reads rows only, never a blob: one tenant query for the whole batch, capped
  at `Engram.Batch.batch_request_max/0` pairs (`{:error, :batch_too_large}`
  above it). Only a servable (`servable/1`) row with a v2 hash can match: a v1
  hash is over the plaintext, which the digest cannot reproduce, so those
  rows (and rows under a rotated key) fall back to a download. Compared only
  within the caller's vault, never across users (spec 2026-12-09 section 4).
  """
  @spec match_digests(map(), map(), [{String.t(), <<_::256>>}]) ::
          {:ok, [%{path: String.t(), content_hash: String.t()}]} | {:error, term()}
  def match_digests(_user, _vault, []), do: {:ok, []}

  def match_digests(_user, _vault, items) when length(items) > @max_batch_request,
    do: {:error, :batch_too_large}

  def match_digests(user, vault, items) when is_list(items) do
    user = fresh_user(user)
    # Last pair wins for a repeated path, in first-seen order.
    digest_of = Map.new(items)
    asked = items |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    with {:ok, filter_key} <- Crypto.dek_filter_key(user),
         {:ok, content_key} <- Crypto.dek_content_hash_key(user) do
      stored =
        matchable_hashes(user, vault, filter_key, Enum.map(asked, &PathSanitizer.sanitize/1))

      matches =
        for path <- asked,
            hash = Map.get(stored, PathSanitizer.sanitize(path)),
            hash == content_hash(content_key, Map.fetch!(digest_of, path)),
            do: %{path: path, content_hash: hash}

      {:ok, matches}
    else
      # No DEK = no attachments to match.
      {:error, :no_dek} -> {:ok, []}
      {:error, _} = error -> error
    end
  end

  # `%{path => content_hash}` for the live, servable, v2-hashed rows at
  # `paths` (sanitized), each at the path it is shown at (`Location`).
  defp matchable_hashes(user, vault, filter_key, paths) do
    vault_id = vault_id(vault)
    at = Location.at_any(user, filter_key, vault_id, paths, Location.named?(user.id, vault_id))

    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(a in scoped_live(user, vault), where: ^at))
      end)

    path_of_hmac = Map.new(paths, &{Crypto.hmac_field(filter_key, &1), &1})
    shown = Location.shown_paths(user, rows)

    rows
    |> Enum.filter(&(&1.content_hash_version == 2 and servable(&1) == :ok))
    |> Enum.flat_map(fn row ->
      case Map.get(shown, row.id) || Map.get(path_of_hmac, row.path_hmac) do
        nil -> []
        path -> [{path, row.content_hash}]
      end
    end)
    |> Map.new()
  end

  defp delete_batch(user, vault, filter_key, sanitized, opts) do
    hmac_by_path = Map.new(sanitized, &{&1, Crypto.hmac_field(filter_key, &1)})

    # batch_soft_delete_rows never returns {:error, _}: a DB failure
    # RAISES (Repo.query! inside the tenant transaction), rolling back
    # the WHOLE batch. All-or-nothing is deliberate — a change from the
    # old per-path independent transactions — and callers see the raise,
    # never a fake `deleted: 0` success.
    {:ok, {deleted_ids, seq_by_hmac}} =
      batch_soft_delete_rows(user, vault, Map.values(hmac_by_path), opts[:op_id])

    # One broadcast per deleted path in input order. No blob delete
    # (#2159): this can run nested in a folder cascade that still rolls
    # back, and a deleted blob cannot.
    if deleted_ids != [], do: :ok = evict_counts(user.id)

    # `origin_device_id:` (#970) lets the calling device drop its own
    # echo, as the single delete does; without it the plugin trashed the
    # files it had just recreated.
    echo = Keyword.take(opts, [:origin_device_id])

    for path <- sanitized, seq = seq_by_hmac[hmac_by_path[path]], seq != nil do
      broadcast_delete(user.id, vault.id, path, seq, echo)
    end

    {:ok, %{deleted: map_size(seq_by_hmac)}}
  end

  # One tenant transaction for the whole batch: find the live rows, allocate a
  # contiguous seq block (one vault-counter UPDATE — same row lock
  # `Vaults.next_seq!/1` takes, so per-vault allocation stays serialized), and
  # soft-delete every row via a single VALUES-join UPDATE that stamps each row
  # its OWN seq (the `(seq, id)` keyset feed requires per-row-distinct,
  # monotonic seqs — N rows must never share one). Returns
  # `{:ok, {deleted_ids, deleted_path_hmacs}}` for the actually-deleted rows.
  defp batch_soft_delete_rows(_user, _vault, [], _op_id), do: {:ok, {[], %{}}}

  defp batch_soft_delete_rows(user, vault, hmacs, op_id) do
    now = DateTime.utc_now(:second)

    # Gated like the single delete (Vaults.SeqGate): concurrent batches to one
    # vault queue without a pool connection. The HMACs were computed before;
    # inside run only the read and the writes. Skips the gate when nested in a
    # caller's transaction (the folder cascade).
    SeqGate.with_tenant(user.id, vault.id, fn ->
      rows =
        from(a in scoped_live(user, vault),
          where: a.path_hmac in ^hmacs,
          order_by: a.id,
          select: {a.id, a.path_hmac}
        )
        |> Repo.all()

      if rows == [] do
        {[], %{}}
      else
        n = length(rows)
        last_seq = Engram.Vaults.next_seq_block!(vault.id, n)

        id_seqs =
          rows
          |> Enum.with_index(last_seq - n + 1)
          |> Enum.map(fn {{id, _hmac}, seq} -> {id, seq} end)

        returned = BulkUpdate.stamp_seqs!(id_seqs, :delete, now)
        deleted_ids = Enum.map(returned, &elem(&1, 0))

        # A second statement rather than a column in `stamp_seqs!`'s VALUES:
        # same transaction, and it keeps that file's pinned Sobelow lines put.
        _ =
          if op_id do
            {_n, _} =
              Repo.update_all(from(a in Attachment, where: a.id in ^deleted_ids),
                set: [delete_op_id: op_id]
              )
          end

        :ok = DownloadCopies.drop_attachments(deleted_ids)
        seq_of = Map.new(id_seqs)
        {deleted_ids, Map.new(returned, fn {id, hmac} -> {hmac, seq_of[id]} end)}
      end
    end)
    |> unwrap_tenant()
  end

  # A live row's blob is missing: queue a restore from bucket versions for
  # its vault (#2159). After commit, and deduped per vault for 10 minutes, so
  # a client reading thousands of them queues one job.
  defp reconcile_blobs(%Attachment{user_id: user_id, vault_id: vault_id}),
    do: Repo.after_commit(fn -> ReconcileAttachmentBlobs.enqueue(user_id, vault_id) end)

  # Live rows carry `content_hash` (#2159), the same HMAC the single GET
  # returns: a client compares it with its local copy to skip a download, or
  # to re-push its bytes when the server lost the blob. Already loaded with
  # the row, so it costs one field per feed row, no extra read.
  defp put_live_content_hash(meta, %Attachment{deleted_at: nil, content_hash: hash}),
    do: Map.put(meta, :content_hash, hash)

  defp put_live_content_hash(meta, _att), do: meta

  @doc """
  Gives each live row in `ids` a fresh seq (one contiguous block), so sync
  clients pull it again. Used after its blob is restored but not yet pinned
  (`Engram.Workers.ReconcileAttachmentBlobs`). Returns how many rows moved.
  """
  @spec bump_seqs(String.t(), String.t(), [String.t()]) :: non_neg_integer()
  def bump_seqs(_user_id, _vault_id, []), do: 0

  def bump_seqs(user_id, vault_id, ids) do
    now = DateTime.utc_now(:second)

    Repo.with_tenant!(user_id, fn ->
      last_seq = Engram.Vaults.next_seq_block!(vault_id, length(ids))

      ids
      |> Enum.sort()
      |> Enum.with_index(last_seq - length(ids) + 1)
      |> BulkUpdate.stamp_seqs!(:touch, now)
      |> length()
    end)
  end

  @doc """
  Brings soft-deleted rows `ids` back to life with a fresh seq each (#2195).
  The only undelete path for attachments: every restore goes through here.

  Takes the vault row lock first (`next_seq_block!/2`), the same lock
  `Engram.Workers.AttachmentBlobGC` claims under, so the two serialize. A row
  is revived only if it still holds its `storage_key`, carries NO GC claim at
  all, and no live row holds its path. A stale claim is refused too: it only
  says the GC run died, not before or after its S3 delete, so the blob may
  be gone. The GC settles it: a row still past its window is re-claimed and
  finalized; one that is no longer due (retention went up after the claim)
  has its blob checked, then its claim dropped (blob there, restorable
  again) or the row finalized (blob gone). Everything else comes back in `unrestored`, so a
  restore either has its blob or is refused; it never leaves a live row
  pointing at nothing.

  `repoint` is the decrypted metas (`id`, `path`, `path_nonce`) of rows whose
  folder reference is re-pointed in the SAME transaction (#2469): a revived
  row keeps the reference it was deleted with, which may name a dead folder
  row under a stamp that still reads current, a state no drift index sees.
  The revive also clears the stamp, so a row revived without a re-point is
  read by path and healed by `Engram.Bookkeeping.Drain`.

  Returns `{:ok, %{restored: ids, unrestored: ids, seqs: %{id => seq}}}`,
  `seqs` holding each restored row's committed seq. Broadcasting is the
  caller's (it has the decrypted paths).
  """
  @spec revive_tombstones(map(), map(), [String.t()], [map()]) ::
          {:ok,
           %{
             restored: [String.t()],
             unrestored: [String.t()],
             seqs: %{String.t() => integer()}
           }}
          | {:error, term()}
  def revive_tombstones(_user, _vault, [], _repoint),
    do: {:ok, %{restored: [], unrestored: [], seqs: %{}}}

  def revive_tombstones(user, vault, ids, repoint) do
    ids = Enum.uniq(ids)
    now = DateTime.utc_now(:second)

    Repo.with_tenant(user.id, fn ->
      # The lock BEFORE the eligibility read, or a claim that commits in
      # between is invisible to it.
      last_seq = Engram.Vaults.next_seq_block!(vault.id, length(ids))

      {_n, revived} =
        Repo.update_all(
          from(a in scoped(user, vault),
            as: :tomb,
            where:
              a.id in ^ids and not is_nil(a.deleted_at) and not is_nil(a.storage_key) and
                is_nil(a.blob_gc_claimed_at) and
                not exists(
                  from(l in Attachment,
                    where:
                      l.user_id == parent_as(:tomb).user_id and
                        l.vault_id == parent_as(:tomb).vault_id and
                        l.path_hmac == parent_as(:tomb).path_hmac and is_nil(l.deleted_at),
                    select: 1
                  )
                ),
            select: a.id
          ),
          set: [deleted_at: nil, delete_op_id: nil, folder_ref_stamp: nil, updated_at: now]
        )

      # Now live, so `stamp_seqs!`'s live-row guard admits them. Unused seqs
      # in the block are gaps, which the feed allows.
      id_seqs =
        revived
        |> Enum.sort()
        |> Enum.with_index(last_seq - length(ids) + 1)

      _ = BulkUpdate.stamp_seqs!(id_seqs, :touch, now)

      back = MapSet.new(revived)
      :ok = repoint_folder_refs(user, vault, Enum.filter(repoint, &MapSet.member?(back, &1.id)))

      if revived != [], do: :ok = evict_counts(user.id)
      %{restored: revived, unrestored: ids -- revived, seqs: Map.new(id_seqs)}
    end)
    |> unwrap_tenant()
  end

  @doc """
  Announces a committed verify verdict on a live row (`Engram.Attachments.Verify`),
  after its transaction: the upsert any write sends, at the row's current
  path, so peers fetch a verified row. A failed one carries
  `blob_missing: true`, which a new plugin build routes into its heal before
  any echo or hash skip (its own `serverHash` already equals the row's).
  """
  @spec announce_verdict(Engram.Accounts.User.t(), Attachment.t()) :: :ok
  def announce_verdict(user, %Attachment{} = att) do
    case Crypto.maybe_decrypt_attachment_fields(att, fresh_user(user)) do
      {:ok, %Attachment{path: path} = att} when is_binary(path) ->
        extra = if att.verified == false, do: %{"blob_missing" => true}, else: %{}
        # Where the row is shown, not its stored path (a folder moved
        # without a cascade leaves that one old).
        shown = Map.get(Location.shown_paths(user, [att]), att.id, path)
        broadcast_attachment(user.id, att.vault_id, "upsert", shown, att, extra)

      # The verdict stands; the next seq replay delivers it.
      _ ->
        :ok
    end
  end

  # Real-time parity: reuse the existing `note_changed` socket event the plugin
  # already dispatches by `kind`. A move fires delete(old) + upsert(new), like
  # Notes.rename. Receive-only on the plugin — it still pushes over HTTP.
  defp broadcast_attachment(
         user_id,
         vault_id,
         event_type,
         path,
         %Attachment{} = att,
         extra \\ %{}
       ) do
    payload = %{
      "event_type" => event_type,
      "kind" => "attachment",
      "path" => path,
      "vault_id" => vault_id,
      # The row's committed seq, as on note events (#609): what a later seq
      # replay returns for it. Additive; a client without it does not fence.
      "seq" => att.seq,
      "mime_type" => att.mime_type,
      "size_bytes" => att.size_bytes,
      "mtime" => Engram.FileTime.mtime(att),
      # Engram#961 (1). Without this a peer that ALREADY holds these exact
      # bytes has to GET the whole attachment — possibly many MB — purely to
      # byte-compare and learn nothing changed. The value was in hand at every
      # emit site; it just was not sent. Same value the REST endpoints serve,
      # so a client can compare the two directly.
      "content_hash" => att.content_hash
    }

    payload = payload |> with_row_id(att) |> Map.merge(extra)
    _ = Broadcast.emit("sync:#{user_id}:#{vault_id}", "note_changed", payload)
    :ok
  end

  # A tombstone's event: only the discriminators a client needs to trash the
  # path, plus the tombstone's committed seq. The one delete builder for both
  # the single and the batch delete. `origin_device_id:` stamps the caller's
  # device (#970) so it can drop its own echo.
  defp broadcast_delete(user_id, vault_id, path, seq, opts) do
    payload = %{
      "event_type" => "delete",
      "kind" => "attachment",
      "path" => path,
      "vault_id" => vault_id,
      "seq" => seq
    }

    payload =
      case Keyword.get(opts, :origin_device_id) do
        device_id when is_binary(device_id) -> Map.put(payload, "device_id", device_id)
        _ -> payload
      end

    _ = Broadcast.emit("sync:#{user_id}:#{vault_id}", "note_changed", payload)
    :ok
  end

  # Upserts carry the row's id and updated_at: the web app builds a tree row
  # from them for a path it has never seen, instead of re-fetching the whole
  # vault tree once per upload. NOT on deletes: the plugin treats a delete's
  # `id` as the NOTE id it addresses and keys CRDT room teardown on it.
  defp with_row_id(%{"event_type" => "upsert"} = payload, att),
    do: Map.merge(payload, %{"id" => att.id, "updated_at" => att.updated_at})

  defp with_row_id(payload, _att), do: payload

  @doc """
  Lists non-deleted attachment metadata for a vault (no content).
  """
  def list_attachments(user, vault) do
    with {:ok, _rows, metas} <- scan_attachments(user, vault), do: {:ok, metas}
  end

  @doc """
  Like `list_attachments/2`, but refuses to answer when any row fails to decrypt.

  `decrypt_each/3` is deliberately tolerant — one corrupt attachment must not
  make a whole vault unlistable. That is right for DISPLAY and wrong for a
  caller about to make a destructive decision from the result: a short list is
  indistinguishable from a short folder, so the folder-delete emptiness guard
  read "N rows I cannot decrypt" as "empty" and cascaded over them. Callers
  that count in order to decide whether to delete use this instead.
  """
  @spec list_attachments_strict(map(), map()) ::
          {:ok, [map()]} | {:error, {:undecryptable_attachments, pos_integer()} | term()}
  def list_attachments_strict(user, vault) do
    with {:ok, rows, metas} <- scan_attachments(user, vault) do
      case length(rows) - length(metas) do
        0 -> {:ok, metas}
        dropped -> {:error, {:undecryptable_attachments, dropped}}
      end
    end
  end

  # decrypt_metadata/2 (via maybe_decrypt_attachment_fields/2) and the
  # extra.() closure below only ever read these columns — everything else on
  # the schema (ciphertext/nonce/hmac fields besides path, storage_key,
  # version, seq, dek_version_pending, ...) was dead weight on the wire and
  # in the decode step. `struct(a, fields)` keeps a real %Attachment{}
  # struct (row_aad/3 pattern-matches `%_{dek_version: v}`), just with
  # only these fields populated.
  # Plus `Location.fields/0`: where a row is shown (S6 step 6).
  @tree_attachment_fields ~w(id dek_version path_ciphertext path_nonce mime_type size_bytes mtime_at updated_at content_hash
                             vault_id deleted_at folder_ref_id folder_ref_stamp name_ciphertext name_nonce name_stamp)a

  @doc "The columns `decrypt_tree_rows/3` needs of a row."
  @spec tree_fields() :: [atom(), ...]
  def tree_fields, do: @tree_attachment_fields

  # Returns the raw rows alongside the decrypted metas so a caller can tell
  # whether `decrypt_each/3` dropped any of them. Each skip is already logged
  # there; this only makes the drop visible in the return value.
  defp scan_attachments(user, vault) do
    user = fresh_user(user)

    Repo.with_tenant(user.id, fn -> raw_tree_rows(user, vault) end)
    |> unwrap_tenant()
    |> case do
      {:ok, atts} -> {:ok, atts, decrypt_tree_rows(atts, user)}
      err -> err
    end
  end

  @doc """
  One page of live attachment metadata, same shape as `list_attachments/2`.
  Keyset-paged on `id` and decrypts only the page. Options: `:limit` (see
  `Engram.Pager.limit/1`), `:cursor` (the previous page's `next_cursor`; none
  means the first page). `next_cursor` is nil on the last page.
  """
  @spec list_attachments_page(map(), map(), keyword()) ::
          {:ok, %{attachments: [map()], next_cursor: String.t() | nil}}
          | {:error, :invalid_cursor | term()}
  def list_attachments_page(user, vault, opts \\ []) do
    user = fresh_user(user)
    scope = Pager.scope(:attachments, user, vault)
    limit = Pager.limit(opts[:limit])

    with {:ok, after_id} <- Pager.decode(scope, opts[:cursor]) do
      query =
        from(a in scoped_live(user, vault),
          order_by: [asc: a.id],
          limit: ^(limit + 1),
          select: struct(a, @tree_attachment_fields)
        )

      query = if after_id, do: where(query, [a], a.id > ^after_id), else: query

      Repo.with_tenant(user.id, fn -> Repo.all(query) end)
      |> unwrap_tenant()
      |> case do
        {:ok, rows} ->
          {page, next_cursor} = Pager.paginate(rows, limit, scope, & &1.id)
          {:ok, %{attachments: decrypt_tree_rows(page, user), next_cursor: next_cursor}}

        err ->
          err
      end
    end
  end

  @doc """
  Raw attachment rows for GET /vault/tree, projected to the columns
  `decrypt_tree_rows/2` (and every current caller of `list_attachments/2`)
  actually reads. MUST run inside the caller's `Repo.with_tenant/2` — pair
  with `decrypt_tree_rows/2`, which does the decrypt work OUTSIDE any
  transaction. See `Notes.raw_tree_note_rows/2` for the notes equivalent,
  and #1211 for why decrypt must stay outside the transaction.
  """
  @spec raw_tree_rows(map(), map()) :: [Attachment.t()]
  def raw_tree_rows(user, vault) do
    from(a in scoped_live(user, vault),
      order_by: [asc: a.updated_at],
      select: struct(a, @tree_attachment_fields)
    )
    |> Repo.all()
  end

  @doc """
  Decrypts `raw_tree_rows/2`'s rows into the same meta shape
  `list_attachments/2` returns (id/path/mime_type/size_bytes/mtime/
  updated_at/content_hash). Skips and logs any row that fails to decrypt —
  same tolerant behavior as `list_attachments/2`. Does no DB access; meant
  to run OUTSIDE any transaction.

  `folder_rows`: every live folder row of the vault (`Notes.live_folder_rows/1`),
  read in the same snapshot as `atts`. Without them the rows' folder chains are read here.
  """
  @spec decrypt_tree_rows([Attachment.t()], map(), [map()] | nil) :: [map()]
  def decrypt_tree_rows(atts, user, folder_rows \\ nil) do
    # Reload if the caller's struct predates an earlier write's DEK
    # provisioning — same discipline scan_attachments/2 applies before its
    # own decrypt_each call, now enforced here instead of trusting every
    # caller (e.g. VaultTreeController) to remember it.
    user = fresh_user(user)

    # Measured like every other bulk path decrypt (:notes, :vault_tree_notes,
    # :manifest_*). Label is caller-agnostic — per-endpoint attribution comes
    # from the OTel request span, not this tag.
    metas =
      Crypto.measure_decrypt_batch(:attachments, length(atts), fn ->
        decrypt_batch(atts, user, fn att, meta ->
          # content_hash rides along so the listing a client sweeps before
          # deciding what to push can answer "you already have these bytes"
          # without a per-file round trip. Additive for every other caller.
          meta
          |> Map.delete(:deleted_at)
          |> Map.put(:id, att.id)
          |> Map.put(:content_hash, att.content_hash)
        end)
      end)

    # Each row where it is shown (`Location`): under a folder moved without
    # a cascade, its folder row's path plus its name.
    Location.put_paths(user, atts, metas, folder_rows)
  end

  @doc """
  The attachments half of `Engram.Folders.restore_op/3`, read-only: the rows
  `which` names in this vault's trash (`Notes.restore_which/0`; by id also
  one no undoable delete stamped), split into what can come back and what
  is skipped (`:path_taken` when a live attachment holds the path,
  `:note_path` when it sits at a note's path (`note_path_gate/1`),
  `:expired` past trash retention: deleted before `cutoff`, or for an
  unstamped one before `Trash.plain_attachment_cutoff/1`).

  Refuses with `{:error, {:limit_reached, :attachment_bytes_cap, limit,
  used}}` when the restorable bytes would take the user past their quota, and
  with `Crypto.key_ready/1`'s error when the key will not load.
  """
  @spec plan_restore(map(), map(), Engram.Notes.restore_which(), DateTime.t()) ::
          {:ok, %{attachments: [map()], skipped: [map()]}} | {:error, term()}
  def plan_restore(user, vault, which, cutoff) do
    user = fresh_user(user)
    plain_cutoff = Trash.plain_attachment_cutoff(DateTime.utc_now())

    with :ok <- Crypto.key_ready(user),
         {:ok, rows} <-
           Repo.with_tenant(user.id, fn ->
             Repo.all(
               from(a in restorable(user, vault, which),
                 select:
                   struct(a, [:deleted_at, :delete_op_id, :path_hmac | @tree_attachment_fields])
               )
             )
           end)
           |> unwrap_tenant() do
      {rows, expired} =
        Enum.split_with(rows, fn row ->
          until =
            if row.delete_op_id, do: cutoff, else: Enum.max([cutoff, plain_cutoff], DateTime)

          DateTime.compare(row.deleted_at, until) != :lt
        end)

      by_id = Map.new(rows, &{&1.id, &1})

      # `path_nonce`: the restore re-points each row's folder reference stamped
      # with the nonce its path was decrypted under (`repoint_folder_refs/3`).
      metas =
        Enum.map(
          decrypt_tree_rows(rows, user),
          &Map.merge(&1, Map.take(by_id[&1.id], [:path_hmac, :path_nonce]))
        )

      # `decrypt_tree_rows/3` leaves out (and logs) a row it cannot read.
      unreadable = rows |> Enum.map(& &1.id) |> Kernel.--(Enum.map(metas, & &1.id))

      # Reviving one announces an upsert over the note (`note_path_gate/1`):
      # it stays in the trash and the rest of the undo goes on.
      {note_paths, metas} = Enum.split_with(metas, &(note_path_gate(&1.path) != :ok))

      taken = held_paths(user, vault, metas)
      {taken, free} = Enum.split_with(metas, &MapSet.member?(taken, &1.path))
      bytes = free |> Enum.map(& &1.size_bytes) |> Enum.sum()

      case validate_storage_cap(user, nil, bytes) do
        :ok ->
          {:ok,
           %{
             attachments: free,
             skipped:
               Enum.map(taken, &%{path: &1.path, kind: "attachment", reason: :path_taken}) ++
                 Enum.map(note_paths, &%{path: &1.path, kind: "attachment", reason: :note_path}) ++
                 Enum.map(expired, &%{id: &1.id, kind: "attachment", reason: :expired}) ++
                 Enum.map(unreadable, &%{id: &1, kind: "attachment", reason: :unreadable})
           }}

        {:error, {:storage_cap_reached, used, limit}} ->
          {:error, {:limit_reached, :attachment_bytes_cap, limit, used}}
      end
    end
  end

  defp restorable(user, vault, op_id) when is_binary(op_id),
    do:
      from(a in scoped(user, vault), where: a.delete_op_id == ^op_id and not is_nil(a.deleted_at))

  defp restorable(user, vault, {:ids, ids}),
    do: from(a in only_trashed(scoped(user, vault)), where: a.id in ^ids)

  @doc """
  The rows of `query` a user deleted whose stored file is still there. A
  move's old-path tombstone never had one (`storage_key` nil); a claimed or
  reaped one is on its way out or gone (`Engram.Workers.AttachmentBlobGC`).
  """
  @spec only_trashed(Ecto.Queryable.t()) :: Ecto.Query.t()
  def only_trashed(query) do
    from(a in query,
      where:
        not is_nil(a.deleted_at) and not is_nil(a.storage_key) and is_nil(a.blob_gc_claimed_at)
    )
  end

  # The paths of `metas` (tombstones, shown at their stored path) a live
  # attachment is shown at (`Location`): a stale stored key holds nothing,
  # a row shown there by name does. Bounded statements, as `settle/3`.
  defp held_paths(user, vault, metas) do
    held =
      user
      |> live_hmacs(vault, Enum.map(metas, & &1.path_hmac))
      |> then(fn hmacs ->
        for m <- metas, MapSet.member?(hmacs, m.path_hmac), into: MapSet.new(), do: m.path
      end)

    vid = vault_id(vault)

    with [_ | _] <- metas,
         true <- Location.named?(user.id, vid),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      paths = Enum.map(metas, & &1.path)
      stale = Repo.with_tenant!(user.id, fn -> stale_at(user, vid, filter_key, paths) end)

      held
      |> MapSet.difference(MapSet.new(stale, fn {_row, stored, _shown} -> stored end))
      |> MapSet.union(MapSet.intersection(MapSet.new(stale, &elem(&1, 2)), MapSet.new(paths)))
    else
      _ -> held
    end
  end

  defp live_hmacs(_user, _vault, []), do: MapSet.new()

  defp live_hmacs(user, vault, hmacs) do
    Repo.with_tenant!(user.id, fn ->
      Repo.all(
        from(a in scoped_live(user, vault), where: a.path_hmac in ^hmacs, select: a.path_hmac)
      )
    end)
    |> MapSet.new()
  end

  @doc """
  Brings back `metas` (from `plan_restore/4`) through `revive_tombstones/4`,
  in chunks, and announces each restored path. Rows the revive refuses (blob
  reaped or mid-reap, path taken since the plan) come back as skipped
  `:unavailable`. `Crypto.key_ready/1`'s error when the key is lost partway:
  the chunks before that stay restored.
  """
  @spec restore_attachments(map(), map(), [map()]) ::
          {:ok, %{restored: [String.t()], skipped: [map()]}} | {:error, term()}
  def restore_attachments(user, vault, metas) do
    metas
    |> Enum.chunk_every(delete_chunk_size())
    |> Enum.reduce_while({:ok, %{restored: [], skipped: []}}, fn chunk, {:ok, acc} ->
      # The key first, for every chunk: the revive names folder rows with it.
      # A row shown elsewhere but stored at a restored path holds its unique
      # slot: repointed next (`settle/3`). One that cannot be skips only its
      # own tombstone (never revived, so never two files at one path).
      with :ok <- Crypto.key_ready(user),
           {chunk, conflicts} = settle_restorable(user, vault, chunk),
           {:ok, %{restored: ids, seqs: seqs}} <-
             revive_tombstones(user, vault, Enum.map(chunk, & &1.id), chunk) do
        back = MapSet.new(ids)
        {restored, refused} = Enum.split_with(chunk, &MapSet.member?(back, &1.id))
        now = DateTime.utc_now(:second)

        for m <- restored do
          fields = Map.take(m, @tree_attachment_fields)
          att = struct(Attachment, Map.merge(fields, %{updated_at: now, seq: seqs[m.id]}))

          broadcast_attachment(user.id, vault.id, "upsert", m.path, att)
        end

        {:cont,
         {:ok,
          %{
            restored: acc.restored ++ Enum.map(restored, & &1.path),
            skipped:
              acc.skipped ++
                Enum.map(refused, &%{path: &1.path, kind: "attachment", reason: :unavailable}) ++
                Enum.map(conflicts, &%{path: &1.path, kind: "attachment", reason: :conflict})
          }}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # `{settled, conflicts}` of a restore chunk's metas: the whole chunk in one
  # `settle/3`, and only when that conflicts, each path on its own.
  # ponytail: per-path settle on conflict, O(chunk) probes; a conflict is a
  # rollback-from-E corner, so the rare path stays simple.
  defp settle_restorable(user, vault, chunk) do
    case settle(user, vault, Enum.map(chunk, & &1.path)) do
      :ok -> {chunk, []}
      {:error, :conflict} -> Enum.split_with(chunk, &(settle(user, vault, [&1.path]) == :ok))
    end
  end

  # A restored row keeps the reference it was deleted with, which may name a
  # folder row the undo could not revive (a live sibling took the name). Point
  # each at the live row for the path just decrypted from it, stamped with the
  # nonce that path was read under (`Rows.attachment_ref/2`): a row whose path
  # moved since keeps the NULL stamp the revive left, for the drain. Runs inside
  # `revive_tombstones/4`'s transaction, after its vault lock (the order every
  # writer takes `Rows.ensure_all/3` in).
  defp repoint_folder_refs(_user, _vault, []), do: :ok

  defp repoint_folder_refs(user, vault, metas) do
    refs =
      Rows.ensure_all!(user, vault.id, Enum.map(metas, &Helpers.extract_folder(&1.path)))

    # One statement for the chunk, however many folders it spans: the stamp is
    # the row's own nonce, matched against the nonce the path was decrypted under.
    _ =
      BulkUpdate.point_attachments(
        Repo,
        Enum.map(metas, fn m ->
          ref = Map.fetch!(refs, Helpers.extract_folder(m.path))
          {Ecto.UUID.dump!(m.id), ref && Ecto.UUID.dump!(ref), m.path_nonce, m.path_nonce}
        end)
      )

    :ok
  end

  @doc """
  Lists attachment metadata directly inside `folder` (non-recursive), mirroring
  `Notes.list_notes_in_folder/3`. Root is `""`. Returns `{:ok, metas}`.
  """
  @spec list_in_folder(map(), map(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_in_folder(user, vault, folder) do
    with {:ok, %{metas: metas}} <- scan_under(user, vault, [folder], direct: true),
         do: {:ok, metas}
  end

  @doc """
  The next `limit` or so of `list_in_folder/3`, in id order, after the
  attachment `after_id` (nil = from the start). Decrypts those rows, not the
  whole folder. The third element is the id to go on after, nil at the end;
  rows whose path no longer matches are dropped, so a page can be short, even
  empty, with more behind it.
  """
  @spec list_in_folder_page(map(), map(), String.t(), String.t() | nil, pos_integer()) ::
          {:ok, [map()], String.t() | nil} | {:error, term()}
  def list_in_folder_page(user, vault, folder, after_id, limit) do
    opts = [direct: true, page: {after_id, limit}]

    with {:ok, %{metas: metas, resume: resume}} <- scan_under(user, vault, [folder], opts),
         do: {:ok, Enum.sort_by(metas, & &1.id), resume}
  end

  @doc """
  The folders (full paths, sorted, never the root) that hold a live attachment
  directly: the ones `list_in_folder/3` answers for. Cached per vault seq
  (`VaultScanCache`): every write that adds, moves, trashes or restores an
  attachment, or renames a folder, takes a new seq.

  A miss decrypts folder names, not attachment paths: each live folder row is
  probed for an attachment whose reference is current, and only the chains of
  those that hold one are opened. The exceptions are the rows on the
  `attachments_folder_ref_stale` predicate, placed by their decrypted path as
  in `scan_under/4`: none once the drain has healed a vault.
  """
  @spec list_folders(map(), map()) :: {:ok, [String.t()]} | {:error, term()}
  def list_folders(user, vault) do
    user = fresh_user(user)

    case Crypto.get_dek(user) do
      {:ok, dek} ->
        {:ok,
         VaultScanCache.read(
           user,
           vault,
           :attachment_folders,
           fn -> raw_folder_rows(user, vault) end,
           &folder_paths(&1, user, dek)
         )}

      {:error, :no_dek} ->
        {:ok, []}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  The folders (full paths, one per attachment, "" the root) of the live
  attachments whose folder reference is not trusted, by decrypted path: none
  once the drain has healed a vault. MUST run inside the caller's tenant block.
  """
  @spec unplaced_folders(map(), map()) :: [String.t()]
  def unplaced_folders(user, vault),
    do: user |> stale_candidates(vault) |> Repo.all() |> folders_by_path(user)

  defp folders_by_path(stale, user),
    do: stale |> decrypt_tree_rows(user) |> Enum.map(&attachment_folder(&1.path))

  # Stale rows first, as in `candidate_rows/4`: a row stamped between the two
  # reads is then in both, never in neither.
  defp raw_folder_rows(user, vault) do
    stale = Repo.all(stale_candidates(user, vault))

    holds_one =
      from(a in scoped_live(user, vault),
        as: :a,
        where: a.folder_ref_id == parent_as(:folder).id,
        where: ^Rows.attachment_ref_current(),
        select: 1
      )

    ids =
      from(f in Rows.scoped(user.id, vault.id),
        as: :folder,
        where: is_nil(f.deleted_at) and f.id != ^Rows.root_id(vault.id),
        where: exists(holds_one),
        select: f.id
      )
      # Unnamed: a generic plan costs an average tenant
      # (docs/context/notes-generic-plan-mis-pick.md).
      |> Repo.all(prepare: :unnamed)

    {stale, ids, Rows.chain_rows(vault.id, ids)}
  end

  defp folder_paths({stale, ids, chains}, user, dek) do
    placed = dek |> Rows.chain_paths(chains, ids) |> Map.values()
    by_path = folders_by_path(stale, user)

    (placed ++ by_path) |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  The live attachments in `folders` (each folder and everything under it, or only
  directly in it with `direct: true`), decrypted, plus how many candidate rows
  would not decrypt: `{:ok, %{metas: [...], unreadable: n}}`.

  The one place a folder operation (rename, delete, move, listing) finds the
  attachments it concerns. It decrypts the folder's own rows, not the vault's:

    * rows whose `folder_ref_id` is in the folder's subtree AND whose reference is
      current (`Rows.attachment_ref_current/0`: stamped with the row's
      `path_nonce`) are trusted by reference;
    * every row on the `attachments_folder_ref_stale` predicate is checked
      against its decrypted path: a writer that rewrote the path without
      re-pointing it (the previous release during a rolling deploy) left a NULL
      or stale reference, or its folder row died (`folders_release_refs` clears
      the stamp), and `Engram.Bookkeeping.Drain` has not healed it yet. Before
      the `FolderTable` version 2 pass has stamped a vault, that is every row
      (the old whole-vault decrypt). A row FolderTable stamped unreadable is
      neither: its folder is unknowable.

  Whatever the route, a row is kept only if its DECRYPTED path is in `folders`: the
  stored path stays authoritative, the reference only narrows what is read.
  """
  @spec scan_under(map(), map(), [String.t()], keyword()) ::
          {:ok,
           %{
             metas: [map()],
             unreadable: non_neg_integer(),
             keyed?: boolean(),
             resume: String.t() | nil
           }}
          | {:error, term()}
  def scan_under(user, vault, folders, opts \\ [])

  def scan_under(_user, _vault, [], _opts),
    do: {:ok, %{metas: [], unreadable: 0, keyed?: true, resume: nil}}

  def scan_under(user, vault, folders, opts) do
    user = fresh_user(user)
    direct? = Keyword.get(opts, :direct, false)
    page = opts[:page]
    folders = Enum.map(folders, &String.trim_trailing(&1, "/"))

    # One snapshot (`Repo.with_tenant_snapshot!/2`): a heal stamping a row
    # between the stale and the placed read cannot hide it.
    {:ok,
     Repo.with_tenant_snapshot!(user.id, fn ->
       candidate_rows(user, vault, folders, direct?, page)
     end)}
    |> unwrap_tenant()
    |> case do
      {:ok, {rows, resume}} ->
        decrypted = decrypt_tree_rows(rows, user)
        metas = Enum.filter(decrypted, &in_folders?(&1.path, folders, direct?))
        found = MapSet.new(metas, & &1.id)

        {:ok,
         %{
           metas: metas,
           resume: resume,
           unreadable: length(rows) - length(decrypted),
           # Every row in the folders can be found by its folder row and
           # name: `name_key`, the trigger's verdict, which the by-name lookup
           # itself reads. And none failed to decrypt.
           keyed?:
             length(rows) == length(decrypted) and
               Enum.all?(rows, &(not MapSet.member?(found, &1.id) or is_binary(&1.name_key)))
         }}

      err ->
        err
    end
  end

  # Everything is a candidate when the root is asked for as a subtree;
  # otherwise the stale rows, then the folders' placed references
  # (`attachments_folder_ref_live`), two statements so each keeps its index.
  # Stale first, as the notes readers read drift first: harmless in the
  # caller's snapshot, and right for a READ COMMITTED caller (a row stamped
  # after the stale read is placed by the time the placed read runs).
  #
  # `page` is `{after_id, limit}` or nil for every row (`list_in_folder_page/5`).
  # Returns the rows and the id the next page resumes after. The stale rows are
  # none once healed, so only the placed ones are limited.
  defp candidate_rows(user, vault, folders, direct?, page) do
    base = candidates(user, vault)

    if not direct? and "" in folders do
      {Repo.all(base), nil}
    else
      stale = user |> stale_candidates(vault) |> after_id(page) |> Repo.all()
      ids = folder_ids(user, vault, folders, direct?)

      trusted =
        if direct? and "" in folders,
          do: dynamic([a], is_nil(a.folder_ref_id) or a.folder_ref_id in ^ids),
          else: dynamic([a], a.folder_ref_id in ^ids)

      placed = Rows.attachment_ref_placed()

      placed_rows =
        from(a in base, where: ^dynamic([a], ^trusted and ^placed))
        |> after_id(page)
        |> first_ids(page)
        |> Repo.all()

      # A row stamped between the two reads (a READ COMMITTED caller) is in
      # both: keep it once.
      rows = Enum.uniq_by(stale ++ placed_rows, & &1.id)

      case resume_id(placed_rows, page) do
        nil -> {rows, nil}
        # Stale rows past the placed page wait for theirs.
        resume -> {Enum.filter(rows, &(&1.id <= resume)), resume}
      end
    end
  end

  defp after_id(query, {id, _limit}) when is_binary(id), do: where(query, [a], a.id > ^id)
  defp after_id(query, _page), do: query

  defp first_ids(query, {_id, limit}), do: from(a in query, order_by: [asc: a.id], limit: ^limit)
  defp first_ids(query, nil), do: query

  defp resume_id(rows, {_id, limit}) when length(rows) == limit, do: List.last(rows).id
  defp resume_id(_rows, _page), do: nil

  # `name_key` too: whether a folder rename may leave the row in place.
  defp candidates(user, vault) do
    from(a in scoped_live(user, vault),
      as: :a,
      select: struct(a, ^[:name_key | @tree_attachment_fields])
    )
  end

  # The rows whose folder reference is not trusted: placed by decrypted path.
  defp stale_candidates(user, vault),
    do: from(a in candidates(user, vault), where: ^Drift.attachments_stale())

  defp folder_ids(user, vault, folders, true), do: Rows.ids_at(user, vault.id, folders)

  defp folder_ids(user, vault, folders, false),
    do: user |> Rows.subtree_refs(vault.id, folders) |> Enum.map(& &1.id)

  defp in_folders?(path, folders, true), do: attachment_folder(path) in folders
  defp in_folders?(path, folders, false), do: Enum.any?(folders, &PathSanitizer.under?(path, &1))

  defp attachment_folder(path) do
    case Path.dirname(path) do
      "." -> ""
      dir -> dir
    end
  end

  # The rows the op-log feed serves. One definition for the page and its head.
  defp feed_rows(user, vault), do: from(a in scoped(user, vault), where: not is_nil(a.seq))

  @doc "The highest seq `list_changes_by_seq/4` can serve, or 0. One index seek."
  @spec feed_head_seq(map(), map()) :: non_neg_integer()
  def feed_head_seq(user, vault) do
    Repo.one(from(a in feed_rows(user, vault), order_by: [desc: a.seq], limit: 1, select: a.seq)) ||
      0
  end

  @doc """
  Seq-cursor change feed over attachments: rows with `(seq, id) > (after_seq,
  after_id)`, ordered by `(seq, id)`, paginated. Mirrors
  `Engram.Notes.list_changes_by_seq/4`.

  Carries the FULL change set — tombstones included (no `deleted_at` filter) so
  deletes flow through the unified `/sync/changes` pull. Per-vault `seq` is
  monotonic and unique, so `(seq, id)` is a stable keyset that never loses or
  duplicates rows across pages.

  Options:

    * `after_id:` — the keyset tiebreak id from the previous page's `next`
      (the `id` component); required to resume mid-`seq`, harmless otherwise.
    * `limit:` — page size, clamped to 1..500 (default 500).

  Each change entry carries `:id`, `:seq`, `:version`, `:deleted`
  (`deleted_at != nil`), plus `:path`, `:mime_type`, `:size_bytes`, `:mtime`,
  `:updated_at`. Returns
  `{:ok, %{changes: [...], has_more: bool, next: {seq, id} | nil}}`.
  """
  @spec list_changes_by_seq(map(), map(), integer(), keyword()) ::
          {:ok, %{changes: [map()], has_more: boolean(), next: {integer(), binary()} | nil}}
          | {:error, term()}
  def list_changes_by_seq(user, vault, after_seq, opts \\ []) when is_integer(after_seq) do
    user = fresh_user(user)
    limit = opts |> Keyword.get(:limit, 500) |> min(500) |> max(1)
    after_id = Keyword.get(opts, :after_id)

    base =
      from(a in feed_rows(user, vault),
        order_by: [asc: a.seq, asc: a.id],
        limit: ^(limit + 1)
      )

    base =
      if after_id do
        # A row comparison, not `seq > s OR (seq = s AND id > i)`: only this
        # form is an index range on (vault_id, seq, id), so a page seeks to its
        # cursor instead of walking the feed from seq 0 (SeqFeedKeysetPlanTest).
        from(a in base,
          where: keyset_gt(a.seq, a.id, after_seq, after_id)
        )
      else
        from(a in base, where: a.seq > ^after_seq)
      end

    Repo.with_tenant(user.id, fn -> Repo.all(base) end)
    |> unwrap_tenant()
    |> case do
      {:ok, atts} ->
        {page, has_more} =
          if length(atts) > limit, do: {Enum.take(atts, limit), true}, else: {atts, false}

        changes =
          page
          |> decrypt_for_feed!(user, fn att, meta ->
            meta
            |> Map.put(:id, att.id)
            |> Map.put(:seq, att.seq)
            |> Map.put(:version, att.version)
            |> Map.put(:deleted, not is_nil(att.deleted_at))
            |> put_live_content_hash(att)
            |> Map.delete(:deleted_at)
          end)
          |> then(&Location.put_paths(user, page, &1))

        next =
          if has_more do
            last = List.last(page)
            {last.seq, last.id}
          end

        {:ok, %{changes: changes, has_more: has_more, next: next}}

      err ->
        err
    end
  end

  # compat(plugin): moved_folder_feed - remove when plugin floor reaches WriteStop.s4_plugin/0 (#2523)
  @doc """
  The moved-folder feed's attachment leg (S6 step 6), the twin of
  `Engram.Notes.list_moved_changes/4`, for clients below
  `Engram.Folders.WriteStop.s4_plugin/0` (`Engram.Sync.moved_feed?/1`), a
  sentinel today, so every released plugin: they key attachments by path
  and do not apply a move from `folder_changed`. For each folder moved without a cascade
  past the cursor, in id order at the folder's seq: every live attachment
  under it not written since the move and shown elsewhere than it is
  stored (`Location`), as a delete at its stored path then an upsert at its
  shown path, both keyed `(folder seq, id)`, the pair the cascade's
  tombstone and repoint gave. A client that saw an intermediate path of a
  folder moved twice keeps that copy until its next manifest pass (the
  shown file is never lost).

  Same options and return as `list_changes_by_seq/4`; `limit` counts
  attachments, so a page holds up to two entries per attachment. Pages
  through one folder at a time (`Notes.MovedFeedSql`, a lazy Merge Append
  per 256 subfolders).
  """
  @spec list_moved_changes(map(), map(), integer(), keyword()) ::
          {:ok, %{changes: [map()], has_more: boolean(), next: {integer(), binary()} | nil}}
  def list_moved_changes(user, vault, after_seq, opts \\ []) when is_integer(after_seq) do
    user = fresh_user(user)
    limit = opts |> Keyword.get(:limit, 500) |> min(500) |> max(1)
    after_id = Keyword.get(opts, :after_id)

    {:ok, picked} =
      Repo.with_tenant(user.id, fn ->
        pick_moved(user.id, vault_id(vault), after_seq, after_id, limit + 1)
      end)

    case picked do
      nil ->
        {:ok, %{changes: [], has_more: false, next: nil}}

      {folder, ids, later?} ->
        {:ok, rows} =
          Repo.with_tenant(user.id, fn ->
            Repo.all(
              from(a in scoped_live(user, vault),
                where: a.id in ^Enum.take(ids, limit),
                order_by: [asc: a.id]
              )
            )
          end)

        has_more = length(ids) > limit or later?

        metas =
          rows
          |> decrypt_for_feed!(user, fn att, meta ->
            meta
            |> Map.merge(%{id: att.id, seq: folder.seq, version: att.version, deleted: false})
            |> put_live_content_hash(att)
            |> Map.delete(:deleted_at)
          end)

        # After the decrypt, which has the key by now: a key that does not load
        # reads here as "nothing moved", and the files kept their old path.
        shown = Location.shown_paths(user, rows)

        changes =
          Enum.flat_map(metas, fn %{path: stored} = up ->
            case Map.get(shown, up.id, stored) do
              ^stored ->
                [up]

              moved ->
                [
                  up |> Map.delete(:content_hash) |> Map.merge(%{deleted: true, pair: true}),
                  %{up | path: moved}
                ]
            end
          end)

        next = if has_more and rows != [], do: {folder.seq, List.last(rows).id}
        {:ok, %{changes: changes, has_more: has_more, next: next}}
    end
  end

  @doc """
  The highest seq above `after_seq` at which `list_moved_changes/4` would
  serve a row, or 0 (`Engram.Notes.moved_head/3`'s twin). Inside the
  caller's tenant transaction.
  """
  @spec moved_head(map(), Ecto.UUID.t(), integer()) :: non_neg_integer()
  def moved_head(user, vault_id, after_seq) do
    vault_id
    |> Rows.moved_since(after_seq, false)
    |> Enum.reverse()
    |> Enum.find_value(0, fn f ->
      if moved_ids(user.id, vault_id, f, nil, 1) != [], do: f.seq
    end)
  end

  # Folders a moved subtree may hold (`Rows.descendant_ids/4`'s cap), as notes.
  @moved_subtree_cap 1_000_000

  # The first moved folder past the cursor with an attachment to serve:
  # `{folder, ids (at most k, id order), whether a moved folder follows}`.
  # Id order inside the folder's seq, resumed by `id > after_id`: a 1.39.x
  # client sends back the max `(seq, id)` it saw as its cursor.
  defp pick_moved(user_id, vault_id, after_seq, after_id, k) do
    folders = Rows.moved_since(vault_id, after_seq, after_id != nil)
    last = length(folders) - 1

    folders
    |> Enum.with_index()
    |> Enum.find_value(fn {f, i} ->
      from_id = if f.seq == after_seq, do: after_id

      case moved_ids(user_id, vault_id, f, from_id, k) do
        [] -> nil
        ids -> {f, ids, i < last}
      end
    end)
  end

  defp moved_ids(user_id, vault_id, f, from_id, k) do
    vault_id
    |> Rows.descendant_ids(f.id, @moved_subtree_cap, user_id: user_id)
    |> then(&Notes.MovedFeedSql.ids(vault_id, &1, :attachments, f.seq, from_id, k))
  end

  @doc """
  Returns storage usage for a vault: total bytes and file count.
  """
  def storage_usage(user, vault) do
    Repo.with_tenant(user.id, fn ->
      from(a in scoped_live(user, vault),
        select: %{
          used_bytes: type(coalesce(sum(a.size_bytes), 0), :integer),
          file_count: count(a.id)
        }
      )
      |> Repo.one()
    end)
    |> unwrap_tenant()
  end

  @doc """
  Returns storage usage for a user across all vaults: total bytes and file count.
  Used by the user-level /user/storage endpoint.
  """
  def storage_usage(user) do
    Repo.with_tenant(user.id, fn ->
      # `count()`, not `count(a.id)`: `id` is never NULL, and the sum then
      # reads `attachments_user_live_size` alone (index-only).
      from(a in Attachment,
        where: a.user_id == ^user.id and is_nil(a.deleted_at),
        select: %{
          used_bytes: type(coalesce(sum(a.size_bytes), 0), :integer),
          file_count: count()
        }
      )
      |> Repo.one()
    end)
    |> unwrap_tenant()
    |> tap(fn
      {:ok, %{used_bytes: used}} -> Engram.Cache.put(:storage_usage, user.id, used)
      _ -> :ok
    end)
  end

  @doc """
  The lifetime-quota check for an upload whose size is known before its bytes
  are, so a raw upload over quota is refused without reading the body. The
  authoritative check inside `upsert_attachment/3` still runs; this only
  answers early, and only when that check is certain to refuse:

    * the same arithmetic (`validate_storage_cap/3`, net of the live file at
      `path`), so it is never stricter;
    * never when the file at `path` has the same size: those may be the same
      bytes, which the upsert answers as a no-op 200 even over quota.

  The common case costs one usage query; the existing-file lookup runs only
  when the upload would not fit on top of current usage.
  """
  @spec check_storage_cap(map(), map(), String.t(), non_neg_integer()) ::
          :ok | {:error, {:storage_cap_reached, integer(), integer()}}
  def check_storage_cap(user, vault, path, size) do
    with n when is_integer(n) and n >= 0 <- Billing.effective_limit(user, :attachment_bytes_cap),
         false <- fits_last_usage?(user, n, nil, size),
         {:ok, %{used_bytes: used}} when used + size > n <- storage_usage(user),
         {:ok, existing} <- existing_at(user, vault, path),
         false <- same_size?(existing, size) do
      validate_storage_cap(user, existing, size)
    else
      _ -> :ok
    end
  end

  @doc """
  `precheck_folder/3` before the body is read, for a path as the client sent
  it. Pass `folder_checked: true` to the upsert that follows, which then does
  not ask twice; the commit still decides under the vault lock. The caller has
  run `Crypto.ensure_dek_loaded/1`.
  """
  @spec check_folder_cap(map(), map(), String.t()) ::
          :ok | {:error, {:folders_cap_reached, non_neg_integer(), non_neg_integer()}}
  def check_folder_cap(user, vault, path),
    do: precheck_folder(user, vault, PathSanitizer.sanitize(path))

  # A key error stands the early check down rather than guessing "no file to
  # net out", which is the stricter answer.
  defp existing_at(user, vault, path) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      path_hmac = Crypto.hmac_field(filter_key, PathSanitizer.sanitize(path))
      {:ok, fetch_existing(user, vault.id, path_hmac)}
    end
  end

  defp same_size?(%Attachment{size_bytes: size}, size), do: true
  defp same_size?(_existing, _size), do: false

  # -- Private helpers --

  # Pricing v2 §G — per-plan max_file_bytes via `Engram.Billing`. When
  # limits aren't enforced (self-host without Paddle), `effective_limit`
  # returns `:unlimited` and uploads are unbounded — operator's call.
  @doc false
  def validate_size(size, user) when is_integer(size) do
    case Billing.effective_limit(user, :max_file_bytes) do
      # A NEGATIVE limit is the "unlimited" sentinel (check_limit/3,
      # normalize_capability/2, Billing.plan_state/1), never a real ceiling.
      # Without this clause an operator lifting the cap with -1 rejects EVERY
      # upload as {:too_large, -1} — and since the client is told the limit is
      # nil, its own pre-gate passes and the rejection arrives unexplained.
      n when is_integer(n) and n < 0 -> :ok
      n when is_integer(n) and size > n -> {:error, {:too_large, n}}
      _ -> :ok
    end
  end

  # Pricing v2 §G — per-plan attachment_bytes_cap (lifetime quota).
  # Compute the net new total: current sum minus the existing row's
  # size (if upserting) plus the new payload size. Sum is scoped to
  # non-deleted rows via storage_usage/1. Runs inside the per-path
  # advisory lock for consistency with the writer's view of `existing`.
  @doc false
  # Whether the user's plan caps attachment storage (same sentinel as
  # validate_storage_cap/3: a negative or absent limit is unlimited).
  # Inside commit_row's transaction: the quota lock and the check, for a
  # capped plan only.
  defp quota_check(user, limit, existing, size) when is_integer(limit) and limit >= 0 do
    :ok = Repo.advisory_lock!(quota_lock_id(user.id))
    storage_cap_at(limit, user, existing, size)
  end

  defp quota_check(_user, _limit, _existing, _size), do: :ok

  @doc """
  Refuses an upload to `path` whose folder would be new in a vault at
  `folders_cap`. Before any bytes; the commit asks again under the vault lock.
  """
  @spec precheck_folder(map(), map(), String.t()) ::
          :ok | {:error, {:folders_cap_reached, non_neg_integer(), non_neg_integer()}}
  def precheck_folder(user, vault, path) do
    case past_folder_cap(user, vault, [path]) do
      %{^path => refusal} -> {:error, refusal}
      _ -> :ok
    end
  end

  @doc """
  The `paths` whose folder would be new in a vault at `folders_cap`:
  `%{path => {:folders_cap_reached, limit, count}}`. Advisory, before any
  upload: the commit decides under the vault lock.
  """
  @spec past_folder_cap(map(), map(), [String.t()]) :: %{
          String.t() => {:folders_cap_reached, non_neg_integer(), non_neg_integer()}
        }
  def past_folder_cap(user, vault, paths) do
    folders = Map.new(paths, &{&1, Helpers.extract_folder(&1)})
    names = folders |> Map.values() |> Enum.uniq() |> List.delete("")

    with [_ | _] <- names,
         cap when is_integer(cap) <- Engram.Folders.cap(user),
         {_fit, [_ | _] = past, count} <-
           Repo.with_tenant!(user.id, fn -> Rows.split_fitting(user, vault.id, names, cap) end) do
      for {path, folder} <- folders,
          folder in past,
          into: %{},
          do: {path, {:folders_cap_reached, cap, count}}
    else
      _ -> %{}
    end
  end

  # The pre-check before the blob PUT: advisory, like check_storage_cap/4.
  # It answers :ok from the last usage this node saw when the upload fits on
  # top of it, and sums fresh otherwise, so it never refuses from a stale
  # value. A lenient answer costs a PUT that quota_check/4 (under the lock,
  # always fresh) then refuses and deletes.
  defp precheck_storage_cap(user, existing, new_size) do
    limit = Billing.effective_limit(user, :attachment_bytes_cap)

    if fits_last_usage?(user, limit, existing, new_size),
      do: :ok,
      else: storage_cap_at(limit, user, existing, new_size)
  end

  defp fits_last_usage?(user, limit, existing, new_size) when is_integer(limit) and limit >= 0 do
    prior = if existing, do: existing.size_bytes, else: 0

    case Engram.Cache.get(:storage_usage, user.id) do
      {:ok, used} -> used - prior + new_size <= limit
      :miss -> false
    end
  end

  defp fits_last_usage?(_user, _limit, _existing, _new_size), do: false

  def validate_storage_cap(user, existing, new_size),
    do:
      storage_cap_at(
        Billing.effective_limit(user, :attachment_bytes_cap),
        user,
        existing,
        new_size
      )

  defp storage_cap_at(limit, user, existing, new_size) do
    case limit do
      # Same unlimited sentinel as validate_size/2 above.
      n when is_integer(n) and n < 0 ->
        :ok

      n when is_integer(n) ->
        {:ok, %{used_bytes: current}} = storage_usage(user)
        prior = if existing, do: existing.size_bytes, else: 0
        after_write = current - prior + new_size

        if after_write > n do
          {:error, {:storage_cap_reached, current, n}}
        else
          # For the next pre-check: never below the usage just summed. A
          # smaller replacement can roll back, and an upload session start
          # (`Uploads`) commits nothing, so `after_write` alone could cache a
          # value below real usage. A high value only makes a pre-check sum
          # fresh.
          Engram.Cache.put(:storage_usage, user.id, max(current, after_write))
          :ok
        end

      _ ->
        :ok
    end
  end

  # The format-v2 row a server-route write commits, for row `att_id`: the
  # file key wrapped for that id (a reprepare rewraps), its path columns,
  # and `content` (hash, mime, size, mtime, storage key) plus `sealing`
  # (upload id, segment layout, storage version).
  defp prepare_upload(user, vault, att_id, path, hmacs, content, file_key) do
    with {:ok, dek} <- Crypto.get_dek(user) do
      {wrapped, key_nonce} = SegmentedCipher.wrap_key(file_key, dek, att_id)

      attrs =
        content
        |> Map.merge(%{wrapped_file_key: wrapped, file_key_nonce: key_nonce})
        |> v2_row_attrs(user, vault)
        |> Map.merge(path_attrs(dek, RowFormat.fresh(att_id), path, hmacs))

      {:ok, attrs}
    end
  end

  @doc false
  # The columns every format-v2 row write sets the same way, merged under
  # `fields` (content, sealing and key columns). Shared by the server route
  # (`upsert_attachment/3`) and the chunked route
  # (`Engram.Attachments.Uploads`), so a v2 row is built in one place
  # (`Format.row_attrs/4`); over a v3 row it clears the index and sealed size.
  @spec v2_row_attrs(map(), map(), map()) :: Format.row_attrs()
  def v2_row_attrs(fields, user, vault), do: Format.row_attrs(2, fields, user, vault)

  @doc """
  `content_hash` v2 (spec 2026-12-09 section 4): `HMAC(content-hash key,
  plaintext_digest)`, the digest being `SegmentedCipher.plaintext_digest/1`
  of the file. The one definition every write path uses (server route,
  chunked, client-sealed), so a file hashes the same whichever route wrote
  it. Hex, as `Crypto.hmac_content_hash/2`. Compared only within one
  user's vault, never across users.
  """
  @spec content_hash(<<_::256>>, <<_::256>>) :: String.t()
  def content_hash(content_key, <<_::256>> = plaintext_digest),
    do: Crypto.hmac_content_hash(content_key, plaintext_digest)

  defp seal(plaintext, file_key, upload_id) do
    case SegmentedCipher.seal_object(plaintext, file_key, upload_id) do
      {:ok, part_size, count, sealed} ->
        {:ok, part_size, count, sealed}

      # Unreachable under any plan's max_file_bytes (11 MB requests).
      :error ->
        {:error, {:too_large, SegmentedCipher.max_size()}}
    end
  end

  @doc false
  # The path columns of an attachment row: ciphertext sealed as `format` says
  # (`RowFormat`: a move rewrites nothing else, and the content envelope
  # follows the same field), the
  # lookup HMACs, the link-resolution keys and the row's own name
  # (`Engram.Notes.Name.keys/6`, O(1) folder rename plan S2). The one place an
  # attachment path is written: create, upload, move, folder move and the
  # move's tombstone all build their path columns here.
  @spec path_attrs(binary(), RowFormat.t(), String.t(), {binary(), binary()}) :: map()
  def path_attrs(dek, %RowFormat{id: att_id} = format, path, {path_hmac, basename_hmac}) do
    path_aad = RowFormat.aad(format, :attachments, :path)
    {path_ct, path_n} = Envelope.encrypt(path, dek, path_aad)
    filter_key = Crypto.dek_filter_key_from_bytes(dek)

    Map.merge(
      %{
        path_ciphertext: path_ct,
        path_nonce: path_n,
        path_hmac: path_hmac,
        basename_hmac: basename_hmac
      },
      Map.new(
        Links.path_keys(filter_key, path, path_n) ++
          Name.keys(:attachments, dek, filter_key, att_id, path, path_n)
      )
    )
  end

  @s3_time_key :engram_attachment_s3_time

  @doc """
  `upsert_attachment/3` timed: `{result, %{total: t, s3: s, processing: t - s}}`,
  native time units, for `[:engram, :attachments, :upload]`. `s3` sums every
  storage PUT the upsert made (a lost race re-PUTs once); `processing` is
  everything else (crypto, Postgres, locks).
  """
  def timed_upsert_attachment(user, vault, attrs) do
    Process.put(@s3_time_key, 0)
    start = System.monotonic_time()
    result = upsert_attachment(user, vault, attrs)
    total = System.monotonic_time() - start
    s3 = Process.delete(@s3_time_key) || 0
    {result, %{total: total, s3: s3, processing: max(total - s3, 0)}}
  end

  defp store_external(key, binary, mime) do
    start = System.monotonic_time()
    result = Storage.written_version(Storage.adapter().put(key, binary, content_type: mime))
    duration = System.monotonic_time() - start

    if Process.get(@s3_time_key),
      do: Process.put(@s3_time_key, Process.get(@s3_time_key) + duration)

    :telemetry.execute([:engram, :attachments, :s3_put], %{duration: duration}, %{
      status: if(match?({:ok, _}, result), do: :ok, else: :error)
    })

    case result do
      {:ok, version} ->
        {:ok, version}

      {:error, reason} ->
        require Logger
        # safe_reason/1, not inspect/1. `storage_key` above is redacted by key, but
        # this value is not: `:reason` is absent from RedactFilter's set, and it
        # goes into the message BODY as well, which nothing filters. For legacy
        # `key` comes from the storage_key column, so an
        # ExAws error that echoes the key would print the path.
        reason_str = Metadata.safe_reason(reason)

        # Reason is inlined into the message (not only metadata) so it's visible
        # in dev too — config/dev.exs strips Logger metadata from the formatter.
        Logger.error(
          "attachment storage PUT failed: #{reason_str}",
          Metadata.with_category(:error, :sync,
            storage_key: key,
            reason: reason_str
          )
        )

        {:error, {:storage, reason}}
    end
  end

  # Reload the user from DB if the in-memory struct doesn't reflect a DEK that
  # was provisioned by an earlier write (the writer's user struct doesn't
  # mutate the caller's). Read paths use this before any DEK derivation.
  defp fresh_user(user), do: Crypto.fresh_user(user)

  @doc false
  # A format 1 object opened whole: `att` with its plaintext in `content`.
  # Shared by the read path and the re-seal (`Engram.Attachments.Reseal`).
  @spec open_whole(Attachment.t(), binary(), map()) ::
          {:ok, Attachment.t()} | {:error, :decrypt_failed | term()}
  def open_whole(%Attachment{content_nonce: nonce} = att, ciphertext, user) do
    aad =
      if is_integer(att.dek_version) and att.dek_version >= 2,
        do: Crypto.aad_for_row(:attachments, :content, att.id),
        else: <<>>

    with {:ok, dek} <- Crypto.get_dek(fresh_user(user)),
         {:ok, plaintext} <- Envelope.decrypt(ciphertext, nonce, dek, aad) do
      {:ok, %{att | content: plaintext}}
    else
      :error -> {:error, :decrypt_failed}
      # The key did not load: the file itself may be fine.
      {:error, _reason} = err -> err
    end
  end

  # `:content` is an atom key on purpose: request params are string-keyed, so
  # a client cannot smuggle it in through the JSON body or the query string.
  # Only the controller's raw-body branch sets it, after a bounded read.
  defp attachment_bytes(%{content: bytes}) when is_binary(bytes), do: {:ok, bytes}

  # compat(plugin): raw_attachment_upload - remove when plugin floor includes Engram-obsidian#555 (#1877)
  # The base64 JSON upload from plugins that predate raw bodies. Costs ~140 ms
  # decode + ~75 ms JSON parse per 10 MB on a normal scheduler.
  defp attachment_bytes(attrs),
    do: decode_base64(attrs["content_base64"] || attrs[:content_base64])

  defp decode_base64(nil), do: {:error, :missing_content}

  defp decode_base64(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, binary} -> {:ok, binary}
      :error -> {:error, :invalid_base64}
    end
  end

  # Returns {:ok, metadata} or {:error, reason}. Callers SKIP + log on error so a
  # single undecryptable ("poison") row — e.g. AAD mismatch after a botched DEK
  # rotation — doesn't crash the whole list and blank every attachment in the
  # vault.
  defp decrypt_metadata(att, user) do
    case Crypto.maybe_decrypt_attachment_fields(att, user) do
      {:ok, decrypted} -> {:ok, metadata(decrypted)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp metadata(att) do
    %{
      path: att.path,
      mime_type: att.mime_type,
      size_bytes: att.size_bytes,
      mtime: Engram.FileTime.mtime(att),
      updated_at: att.updated_at,
      deleted_at: att.deleted_at
    }
  end

  # One NIF call for the whole list (the same batch the sync manifest uses)
  # instead of a get_dek + NIF round trip per row. The AAD per row is the one
  # row_aad/3 builds: the row's own id when dek_version >= the bound
  # version, empty for legacy rows. Any failure (a corrupt or mis-bound row,
  # a nil-ciphertext legacy row, no DEK) falls back to decrypt_each/3, so the
  # skip-and-log behavior and every result stay exactly what they were. A key
  # that exists but does not load raises: it is not every row being damaged.
  # ponytail: one bad row costs the vault the old per-row path on every read;
  # split the batch around it if that ever shows up in the decrypt metrics.
  defp decrypt_batch([], _user, _extra), do: []

  defp decrypt_batch(atts, user, extra) do
    dek = Crypto.dek_or_nil!(user)

    with true <- is_binary(dek) and Enum.all?(atts, &is_binary(&1.path_ciphertext)),
         fields =
           Enum.map(atts, fn att ->
             {Ecto.UUID.dump!(att.id), Crypto.aad_bound?(att.dek_version), att.path_ciphertext,
              att.path_nonce}
           end),
         {:ok, paths} <-
           Envelope.decrypt_many(dek, Crypto.aad_prefix(:attachments, :path), fields) do
      Enum.zip_with(atts, paths, fn att, path -> extra.(att, metadata(%{att | path: path})) end)
    else
      _ -> decrypt_each(atts, dek, extra)
    end
  end

  # Decrypts each row, skipping (and logging) any that fail. `extra.(att, meta)`
  # post-processes a successful metadata map (e.g. drop :deleted_at, add :id).
  defp decrypt_each(atts, dek, extra) do
    Enum.flat_map(atts, fn att ->
      case Crypto.decrypt_attachment_fields_under(att, dek) do
        {:ok, decrypted} ->
          [extra.(att, metadata(decrypted))]

        {:error, reason} ->
          log_skipped(att, reason)
          []
      end
    end)
  end

  # `decrypt_each/3` for a seq feed: leaves a row out only once it is proven
  # damaged (`Unreadable`), else raises, so no cursor passes a file that is fine.
  defp decrypt_for_feed!(atts, user, extra) do
    {changes, left_out} =
      Enum.reduce(atts, {[], []}, fn att, {changes, left_out} ->
        case decrypt_metadata(att, user) do
          {:ok, meta} ->
            {[extra.(att, meta) | changes], left_out}

          {:error, reason} ->
            :ok = Unreadable.closed!(att, user, reason)
            {changes, [att | left_out]}
        end
      end)

    :ok = Unreadable.confirm_damaged!(left_out, user)
    Enum.each(left_out, &log_skipped(&1, :decrypt_failed))
    Enum.reverse(changes)
  end

  defp log_skipped(att, reason) do
    require Logger

    Logger.error(
      "Skipping undecryptable attachment",
      Metadata.with_category(:error, :sync,
        attachment_id: att.id,
        reason: Metadata.safe_reason(reason)
      )
    )
  end

  defp unwrap_tenant({:ok, {:ok, result}}), do: {:ok, result}
  defp unwrap_tenant({:ok, {:error, _} = err}), do: err
  defp unwrap_tenant({:ok, result}), do: {:ok, result}
  defp unwrap_tenant({:error, _} = err), do: err

  # The cached vault content counts (`:note_counts`). The note_counts_changed
  # trigger evicts every node on commit; this makes the writing node coherent
  # without waiting for its NOTIFY. Engram.Cache.evict/2 waits for the commit.
  defp evict_counts(user_id), do: Engram.Cache.evict(:note_counts, user_id)
end
