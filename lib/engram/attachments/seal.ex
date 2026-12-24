defmodule Engram.Attachments.Seal do
  @moduledoc """
  Server-side format v3 sealing of staged (MCP) uploads (spec
  `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md` section 5). The
  agent PUT plaintext parts into the private staging bucket; this module
  streams that object one 8 MiB segment at a time, checks each against the
  SHA-256 S3 recorded for its part, seals it with the v3 core
  (`Native.segment_seal_v3/5`), packs the sealed segments into parts with
  the core's packing rule (`Native.segment_part_closes_v3/2`, never an
  Elixir copy of it), writes the sealed object into the attachments bucket,
  commits the row pending its usual read-back (`Uploads.commit/6` with the
  compare-and-set base) and deletes the staging object. A small file is read
  back first and commits verified.

  The only module that opens `part_sums_ct` (the per-part SHA-256 values,
  sealed under the file key: raw unkeyed chunk hashes in Postgres would be
  a confirm-this-file oracle).

  Every session write here is a column-scoped `update_all` on its own
  columns, never a changeset of a struct loaded earlier: a DEK rotation may
  rewrap the session's key and path columns while a seal runs.

  Storage first: the staging object is deleted before `staging_key` is
  cleared (`Uploads.release_staging/2`). Part checksums, the digest, URLs
  and keys never reach a log line or telemetry.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Direct
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Attachments.Uploads
  alias Engram.Attachments.VerifyLane
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata
  alias Engram.Native
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Storage.MimeWhitelist
  alias Engram.Vaults.Vault
  alias Engram.Workers.SealAttachment

  # AAD of the sealed part sums: this prefix, then the raw 16-byte upload id.
  @sums_aad "attachments\0staged-part-sums\0"
  @event [:engram, :attachments, :staged_seal]
  @small_queue "attachment_seal_small"
  # Segment GETs in flight when a small file is read back: all it has.
  @read_back_concurrency 2

  @doc "The telemetry event of each seal run's outcome (section 11)."
  def event, do: @event

  # ── Part sums ──────────────────────────────────────────────────────

  @doc """
  The per-part SHA-256 values (32 bytes each, in part order) sealed under
  the session's file key as one merged envelope (format 0), AAD
  `"attachments\\0staged-part-sums\\0" || upload_id`.
  """
  @spec seal_part_sums([<<_::256>>], <<_::256>>, Ecto.UUID.t()) :: binary()
  def seal_part_sums(sums, <<_::256>> = file_key, upload_id) do
    {ct, nonce} = Native.envelope_seal(IO.iodata_to_binary(sums), file_key, aad(upload_id), :none)
    Envelope.merge(nonce, ct)
  end

  @doc """
  Writes `sums` sealed onto open session `up` (column-scoped, while it is
  still open). Before the staging CompleteMultipartUpload, so a complete
  retried after a crash there still has them.
  """
  @spec store_part_sums(map(), map(), Upload.t(), [<<_::256>>], <<_::256>>) :: :ok
  def store_part_sums(user, vault, %Upload{} = up, sums, file_key) do
    ct = seal_part_sums(sums, file_key, up.id)

    {:ok, _} =
      RotationGate.ungated(fn ->
        Repo.with_tenant(user.id, fn ->
          Repo.update_all(
            from(u in Uploads.scoped(user, vault),
              where: u.id == ^up.id and is_nil(u.completed_at) and is_nil(u.sealing_at)
            ),
            set: [part_sums_ct: ct, updated_at: DateTime.utc_now(:second)]
          )
        end)
      end)

    :ok
  end

  @doc """
  The session's per-part SHA-256 values, opened under `file_key`:
  `{:ok, sums}` (one per part), or `{:error, :no_part_sums}` when none were
  stored or they do not open.
  """
  @spec part_sums(Upload.t(), <<_::256>>) :: {:ok, [<<_::256>>]} | {:error, :no_part_sums}
  def part_sums(%Upload{part_sums_ct: ct, part_count: count} = up, <<_::256>> = file_key)
      when is_binary(ct) do
    with {:ok, body, nonce} <- Envelope.split_merged(ct),
         {:ok, plain} <- Envelope.decrypt(body, nonce, file_key, aad(up.id)),
         true <- byte_size(plain) == count * 32 do
      {:ok, for(<<sum::binary-32 <- plain>>, do: sum)}
    else
      _ -> {:error, :no_part_sums}
    end
  end

  def part_sums(%Upload{}, _file_key), do: {:error, :no_part_sums}

  defp aad(upload_id), do: @sums_aad <> SegmentedCipher.upload_id_bytes(upload_id)

  @doc """
  The session's seal job: unique on `upload_id`, with the tenant, the vault
  and `size_bytes` (which `VerifyLane` sums, so the lane sees seal backlog).
  A file the single request could carry goes on its own queue, which no
  large file can hold up (`Uploads.small_staged?/1`).
  """
  @spec job(Upload.t()) :: Oban.Job.changeset()
  def job(%Upload{} = up) do
    SealAttachment.new(
      %{
        "upload_id" => up.id,
        "user_id" => up.user_id,
        "vault_id" => up.vault_id,
        "size_bytes" => up.size_bytes
      },
      queue: if(Uploads.small_staged?(up.size_bytes), do: @small_queue, else: VerifyLane.queue())
    )
  end

  # ── The run ────────────────────────────────────────────────────────

  @doc """
  One seal run for job `args` (section 5): `:ok` once the session is
  committed, superseded, failed or gone (its staging object deleted),
  `{:snooze, reason}` while a rotation holds the user, `{:error, reason}`
  on a storage error (the job retries from segment 0, or from the commit
  when the sealed object was already assembled).
  """
  # No @spec: dialyzer's overspecs check flags any wider return type than
  # the exact atoms it infers, and those follow every storage error shape.
  def run(%{"upload_id" => id, "user_id" => user_id} = args) do
    case load(user_id, id) do
      nil ->
        gone(args, nil)

      %Upload{server_seal: true} = up ->
        cond do
          up.completed_at || up.superseded_at || up.seal_error -> finish(up)
          is_nil(up.sealing_at) -> :ok
          true -> sealing(up, args)
        end

      %Upload{} ->
        :ok
    end
  end

  @doc """
  The last attempt failed (`SealAttachment` on its final try): the session
  ends `failed`, its staging object and this job's sealed object go.
  """
  @spec give_up(map()) :: :ok
  def give_up(%{"upload_id" => id, "user_id" => user_id} = args) do
    _ =
      case load(user_id, id) do
        %Upload{server_seal: true, completed_at: nil} = up -> fail(up, "failed", nil)
        %Upload{} = up -> finish(up)
        nil -> gone(args, nil)
      end

    :ok
  end

  defp load(user_id, id) do
    {:ok, up} =
      Repo.with_tenant(user_id, fn ->
        Repo.one(from(u in Upload, where: u.id == ^id and u.user_id == ^user_id))
      end)

    up
  end

  defp sealing(up, args) do
    with %{} = user <- Accounts.get_user(up.user_id),
         user = Crypto.fresh_user(user),
         :ok <- Attachments.rotation_gate(user, up.dek_version),
         {:ok, file_key} <- unwrap(user, up),
         {:ok, sums} <- part_sums(up, file_key) do
      if up.assembled_at,
        do: commit(user, up, file_key, nil, nil),
        else: seal(user, up, file_key, sums)
    else
      nil -> gone(args, nil)
      {:error, :rotation_in_progress} -> {:snooze, :rotation_in_progress}
      {:error, :unwrap_failed} -> {:snooze, :unwrap_failed}
      {:error, :no_part_sums} -> fail(up, "part_sums", nil)
    end
  end

  defp unwrap(user, up) do
    case Uploads.file_key(user, up, up.attachment_id) do
      {:ok, key} -> {:ok, key}
      {:error, _} -> {:error, :unwrap_failed}
    end
  end

  # Steps 2 to 5: a fresh final multipart upload, every segment streamed,
  # checked, sealed and packed, the digest matched, the index sealed, the
  # final object assembled and recorded (guarded on this run's upload id).
  defp seal(user, up, file_key, sums) do
    started = System.monotonic_time(:millisecond)
    :ok = abort_previous_final(up)
    key = Storage.object_key(up.user_id, up.vault_id, Ecto.UUID.generate())

    case Storage.adapter().start_multipart(key, checksum: :sha256) do
      {:ok, mpu} ->
        final = %{
          user_id: up.user_id,
          vault_id: up.vault_id,
          key: key,
          mpu: mpu,
          assembled?: false
        }

        if record_final(up, final),
          do: stream(user, up, file_key, sums, final, started),
          else: lost(up, final)

      {:error, reason} ->
        {:error, {:storage, Metadata.safe_reason(reason)}}
    end
  end

  defp stream(user, up, file_key, sums, final, started) do
    object = %{
      plaintext: true,
      storage_key: up.staging_key || up.storage_key,
      storage_opts: Storage.staging_opts(),
      version_id: nil,
      size_bytes: up.size_bytes,
      segment_size: up.part_size,
      segment_count: up.part_count,
      upload_id: up.id
    }

    acc = %{
      sums: List.to_tuple(sums),
      key: file_key,
      uid: SegmentedCipher.upload_id_bytes(up.id),
      count: up.part_count,
      final: final,
      buf: [],
      buf_len: 0,
      first: 0,
      lens: [],
      plan: [],
      parts: []
    }

    case Attachments.read_back_digest(object, file_key, each: {acc, &segment/3}) do
      {:ok, digest, acc} ->
        if digest == Native.segment_digest_of_chunk_hashes(sums),
          do: assemble(user, up, file_key, digest, acc, started),
          else: fail(up, "hash_mismatch", final)

      {:error, :hash_mismatch} ->
        fail(up, "hash_mismatch", final)

      {:error, {:storage, :not_found}} ->
        fail(up, "staging_expired", final)

      {:error, :segment_corrupt} ->
        fail(up, "hash_mismatch", final)

      {:error, {:storage, reason}} ->
        _ = cleanup_final(final)
        {:error, {:storage, Metadata.safe_reason(reason)}}

      {:error, reason} ->
        _ = cleanup_final(final)
        {:error, reason}
    end
  end

  # One plaintext segment: checked against its part's SHA-256 before it is
  # sealed (fail fast), sealed v3, appended to the part buffer; the core's
  # packing rule says when the part closes, and a closed part is uploaded
  # with its SHA-256 (the final upload is checksummed).
  defp segment(i, plain, acc) do
    if :crypto.hash(:sha256, plain) != elem(acc.sums, i) do
      {:error, :hash_mismatch}
    else
      case Native.segment_seal_v3(plain, acc.key, acc.uid, i, acc.count) do
        sealed when is_binary(sealed) ->
          len = acc.buf_len + byte_size(sealed)

          acc = %{
            acc
            | buf: [acc.buf, sealed],
              buf_len: len,
              lens: [byte_size(sealed) | acc.lens]
          }

          if Native.segment_part_closes_v3(len, i + 1 == acc.count),
            do: upload_part(acc, i),
            else: {:ok, acc}

        :error ->
          {:error, :seal_failed}
      end
    end
  end

  defp upload_part(acc, last) do
    body = IO.iodata_to_binary(acc.buf)
    sum = Base.encode64(:crypto.hash(:sha256, body))
    n = length(acc.parts) + 1

    case Storage.adapter().upload_part(acc.final.key, acc.final.mpu, n, body,
           checksum_sha256: sum
         ) do
      {:ok, etag} ->
        {:ok,
         %{
           acc
           | buf: [],
             buf_len: 0,
             first: last + 1,
             plan: [{n, acc.first, last, byte_size(body)} | acc.plan],
             parts: [%{part_number: n, etag: etag, checksum_sha256: sum} | acc.parts]
         }}

      {:error, reason} ->
        {:error, {:storage, reason}}
    end
  end

  defp assemble(user, up, file_key, digest, acc, started) do
    lens = Enum.reverse(acc.lens)
    plan = Enum.reverse(acc.plan)
    final = acc.final

    with index when is_binary(index) <-
           Native.segment_index_seal(lens, file_key, acc.uid, up.size_bytes),
         {:ok, version} <-
           final.key
           |> Storage.adapter().complete_multipart_upload(final.mpu, Enum.reverse(acc.parts))
           |> Storage.written_version() do
      final = %{final | assembled?: true}

      fields = [
        part_plan: Direct.encode_plan(plan),
        sealed_size: Enum.sum(lens),
        segment_index: index,
        sealed_version_id: version
      ]

      if record_assembled(up, final, fields) do
        commit(user, load(up.user_id, up.id), file_key, digest, started)
      else
        lost(up, final)
      end
    else
      :error ->
        fail(up, "failed", final)

      {:error, reason} ->
        _ = cleanup_final(final)
        {:error, {:storage, Metadata.safe_reason(reason)}}
    end
  end

  # Step 2's record: the final object this run writes, while the session
  # may still commit. `false`: it ended or vanished meanwhile.
  defp record_final(up, final) do
    update_session(up, dynamic([u], is_nil(u.assembled_at)),
      sealed_key: final.key,
      sealed_upload_id: final.mpu
    )
  end

  # Step 5's record, guarded on this run's upload id so a duplicate run
  # never overwrites another run's final object pointer.
  defp record_assembled(up, final, fields) do
    update_session(
      up,
      dynamic([u], u.sealed_upload_id == ^final.mpu),
      fields ++ [assembled_at: DateTime.utc_now(:second)]
    )
  end

  defp update_session(up, guard, set) do
    now = DateTime.utc_now(:second)

    {:ok, {n, _}} =
      RotationGate.ungated(fn ->
        Repo.with_tenant(up.user_id, fn ->
          Repo.update_all(
            from(u in Upload,
              where:
                u.id == ^up.id and u.user_id == ^up.user_id and is_nil(u.completed_at) and
                  is_nil(u.superseded_at) and is_nil(u.seal_error),
              where: ^guard
            ),
            set: set ++ [updated_at: now]
          )
        end)
      end)

    n == 1
  end

  # Step 6: the shared commit, pending its read-back, with the row pointing
  # at the sealed object and the compare-and-set base complete recorded.
  # The content hash is taken under the user's current content-hash key
  # from the digest (recomputed this run, or on the `assembled_at` path
  # derived from the stored sums, which the run that assembled matched).
  defp commit(_user, nil, _file_key, _digest, _started), do: :ok

  defp commit(user, %Upload{} = up, file_key, digest, started) do
    with {:ok, vault} <- vault(up),
         {:ok, digest} <- digest_for(up, file_key, digest),
         {:ok, verified?} <- read_back(up, file_key, digest),
         {:ok, content_key} <- Crypto.dek_content_hash_key(user) do
      hash = Attachments.content_hash(content_key, digest)
      sealed = %{up | storage_key: up.sealed_key, storage_version_id: up.sealed_version_id}

      case Uploads.commit(user, vault, sealed, file_key, hash,
             seal_base: {up.seal_base_id, up.seal_base_storage_key},
             verified: verified?
           ) do
        {:ok, _att} ->
          outcome(up, :committed, started)
          finish(up)

        {:unchanged, att} ->
          _ = Uploads.adopt(user, vault, up, att)
          _ = delete_sealed(up)
          outcome(up, :adopted, started)
          :ok

        {:error, :superseded} ->
          _ = Uploads.mark_terminal(user, vault, up, :superseded_at, nil)
          outcome(up, :superseded, started)
          finish(load(up.user_id, up.id) || up)

        {:error, :rotation_in_progress} ->
          {:snooze, :rotation_in_progress}

        # The claim found the session no longer open: committed by a
        # duplicate run, or aborted, superseded or expired meanwhile.
        {:error, :not_found} ->
          case load(up.user_id, up.id) do
            nil -> gone(%{"user_id" => up.user_id, "upload_id" => up.id}, final_of(up))
            now -> finish(now)
          end

        {:error, {:storage_cap_reached, _, _}} ->
          fail(up, "quota", final_of(up))

        {:error, {:folders_cap_reached, _, _}} ->
          fail(up, "folder_limit", final_of(up))

        {:error, :direct_refused_unverified} ->
          fail(up, "refused_unverified", final_of(up))

        {:error, :note_path} ->
          fail(up, "note_path", final_of(up))

        {:error, {:storage, reason}} ->
          {:error, {:storage, Metadata.safe_reason(reason)}}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :vault_gone} ->
        gone(%{"user_id" => up.user_id, "upload_id" => up.id}, final_of(up))

      {:error, :no_part_sums} ->
        fail(up, "part_sums", final_of(up))

      # Nothing was committed: the path keeps the file it had.
      {:error, :read_back_failed} ->
        fail(up, "failed", final_of(up))

      {:error, _} = err ->
        err
    end
  end

  # A small file's stored object is read back here, before its row exists, so
  # a reader sees the old file or the new one and never `verify_pending`.
  # `{:ok, false}`: a large one, which commits pending `VerifyAttachment`
  # (reading it twice in one job would double an already long run).
  defp read_back(up, file_key, digest) do
    if Uploads.small_staged?(up.size_bytes) do
      %Attachment{
        encryption_version: up.format,
        storage_key: up.sealed_key,
        storage_version_id: up.sealed_version_id,
        size_bytes: up.size_bytes,
        upload_id: up.id
      }
      |> struct!(Uploads.format_attrs(up))
      |> Attachments.stored_object()
      |> Attachments.read_back_digest(file_key, concurrency: @read_back_concurrency, exact: true)
      |> case do
        {:ok, ^digest} -> {:ok, true}
        {:ok, _other} -> {:error, :read_back_failed}
        {:error, :segment_corrupt} -> {:error, :read_back_failed}
        {:error, {:storage, reason}} -> {:error, {:storage, Metadata.safe_reason(reason)}}
      end
    else
      {:ok, false}
    end
  end

  defp digest_for(_up, _file_key, digest) when is_binary(digest), do: {:ok, digest}

  defp digest_for(up, file_key, nil) do
    with {:ok, sums} <- part_sums(up, file_key) do
      case Native.segment_digest_of_chunk_hashes(sums) do
        d when is_binary(d) -> {:ok, d}
        :error -> {:error, :no_part_sums}
      end
    end
  end

  defp vault(up) do
    {:ok, vault} =
      Repo.with_tenant(up.user_id, fn ->
        Repo.one(from(v in Vault, where: v.id == ^up.vault_id and v.user_id == ^up.user_id))
      end)

    if vault, do: {:ok, vault}, else: {:error, :vault_gone}
  end

  # ── Endings ────────────────────────────────────────────────────────

  # Step 7, and the only step a re-run of an ended session takes: a
  # superseded or failed session's own sealed object (or open final upload)
  # goes, then the staging object, then the pointer. A failed storage call
  # retries the job (which only deletes).
  defp finish(%Upload{} = up) do
    _ = if up.superseded_at || up.seal_error, do: cleanup_final(final_of(up))

    case Uploads.release_staging(up, :seal) do
      :ok -> :ok
      {:error, reason} -> {:error, {:storage, Metadata.safe_reason(reason)}}
    end
  end

  # A terminal seal failure: the session ends `failed` (nothing committed),
  # this run's final object goes, then the staging object.
  defp fail(up, reason, final) do
    _ = Uploads.mark_terminal(%{id: up.user_id}, %{id: up.vault_id}, up, :seal_error, reason)
    _ = cleanup_final(final)
    outcome(up, reason, nil)
    finish(load(up.user_id, up.id) || %{up | staging_key: nil})
  end

  # Ended or vanished between this run's reads and its record: its own
  # final object goes, and the ended session's cleanup runs.
  defp lost(up, final) do
    _ = cleanup_final(final)

    case load(up.user_id, up.id) do
      nil -> gone(%{"user_id" => up.user_id, "upload_id" => up.id}, nil)
      now -> finish(now)
    end
  end

  # The row is gone (expired, vault or account deleted): the staging key
  # from the job's args (a missing key is success), and this run's final
  # object if it made one.
  defp gone(%{"user_id" => user_id, "upload_id" => id}, final) do
    _ = cleanup_final(final)

    if Storage.staging_bucket() do
      key = Storage.staging_key(user_id, id)

      case Storage.adapter().delete(key, Storage.staging_opts()) do
        :ok ->
          :ok

        {:error, reason} ->
          Uploads.staged_cleanup_failed(:seal, nil, reason)
          {:error, {:storage, Metadata.safe_reason(reason)}}
      end
    else
      :ok
    end
  end

  # The final object a session row records, as this module tracks it.
  defp final_of(%Upload{sealed_key: nil}), do: nil

  defp final_of(%Upload{} = up),
    do: %{
      user_id: up.user_id,
      vault_id: up.vault_id,
      key: up.sealed_key,
      mpu: up.sealed_upload_id,
      assembled?: up.assembled_at != nil
    }

  # A previous run's final upload that never completed: aborted before this
  # run starts its own (NoSuchUpload counts as done).
  defp abort_previous_final(%Upload{sealed_upload_id: nil}), do: :ok

  defp abort_previous_final(%Upload{} = up) do
    _ = cleanup_final(%{final_of(up) | assembled?: false})
    :ok
  end

  # Ciphertext in the versioned attachments bucket, never referenced by a
  # row: an open final upload is aborted, an assembled object deleted
  # (unless a row points at it: a duplicate run's commit).
  defp cleanup_final(nil), do: :ok

  defp cleanup_final(%{key: key, mpu: mpu, assembled?: false}),
    do: Uploads.abort_storage(key, mpu)

  defp cleanup_final(%{key: key, assembled?: true} = final) do
    if Attachments.blob_referenced?(%{id: final.user_id}, final.vault_id, key),
      do: :ok,
      else: Uploads.delete_object(key)
  end

  defp delete_sealed(%Upload{} = up), do: cleanup_final(final_of(up))

  # Section 11's outcome event: bytes, duration and result (`committed`,
  # `adopted`, `superseded`, or the failure: `hash_mismatch`,
  # `staging_expired`, `failed`, ...) by mime class only (no user, no path,
  # no key, no checksum).
  defp outcome(up, result, started) do
    duration = if started, do: System.monotonic_time(:millisecond) - started, else: 0

    :telemetry.execute(
      @event,
      %{
        count: 1,
        plaintext_bytes: up.size_bytes,
        sealed_bytes: up.sealed_size || 0,
        duration_ms: duration
      },
      %{result: to_string(result), mime_class: MimeWhitelist.mime_class(up.mime_type)}
    )
  end
end
