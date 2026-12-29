defmodule Engram.Attachments.Verify do
  @moduledoc """
  The read-back of a client-sealed (direct-to-S3) attachment write, its
  verdict, the stuck-row sweep and the operator re-verify (Engram #2896,
  spec `docs/superpowers/specs/2026-12-09-direct-s3-attachments.md`
  section 4).

  A direct complete commits its row `verified = nil` (pending) and inserts a
  `Engram.Workers.VerifyAttachment` job in the same transaction. The job
  reads every segment of the pinned object version, opens it under the
  row's file key, checks the reader rules and recomputes the v2
  `content_hash`. Only a real verdict marks a row `false`: a segment that
  does not open, a reader-rule failure, or a hash mismatch. A storage
  error retries the job; a key that does not unwrap snoozes it.

  `false` keeps the client's claimed hash. `Engram.Attachments` treats a
  `false` row as a row whose blob is missing (410 `blob_missing`, and an
  identical upload rewrites it), so the uploader's existing heal replaces
  it through the server route.

  A hash is compared only under the key version it was made with
  (`content_hash_key_version`): a row whose version is not the user's
  current one is never marked verified. It ends `false` with
  `needs_reupload` and no S3 read (the stale-key rule).

  A recheck (`queue_recheck/2`, #3453) reads another version of a decided
  row's object back, the one a restore copied, and pins the row to it only
  when the bytes are the row's own.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Format
  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Vaults.SeqGate
  alias Engram.Workers.VerifyAttachment

  require Logger

  # Counted re-enqueues before the sweep sends a give-up instead.
  @give_up_after 3
  # A pending row older than this is stuck: the alert fires and the sweep
  # re-enqueues it. Past Lifeline's 60-minute rescue of a job a deploy cut.
  @stuck_after_s 75 * 60
  # Segment GETs in flight per job, under the read-back's own bound of
  # 32 MiB of sealed bytes in flight (`Attachments.read_back_digest/3`).
  @read_concurrency 8
  # The give-up's presence probe, best effort.
  @probe_timeout_ms 5_000
  # Sweep paging.
  @page 100
  @budget_ms 50_000

  # The default re-verify set: give-up reasons, whose bytes may be fine.
  @give_up_reasons [:s3_forbidden, :s3_missing, :retries_exhausted]
  # Real verdicts, re-verified only with `force: true`.
  @verdict_reasons [:open_failed, :hash_mismatch]

  @doc "Counted re-enqueues after which the sweep gives a row up."
  def give_up_after, do: @give_up_after

  @doc "Seconds after which a pending row counts as stuck."
  def stuck_after_seconds, do: @stuck_after_s

  @doc """
  The verify queue for a row of this format (`Format.queue_for/1`): v3 rows
  on `attachment_verify_v3`, the rest on `attachment_verify`. Used by the
  direct complete, the sweep and `reverify/2` through `job/2`.
  """
  defdelegate queue_for(row_or_format), to: Format

  @doc """
  The `VerifyAttachment` job for one pending row version, on its format's
  queue (`queue_for/1`). Args carry no key material, digest or path: the
  row id, the four fields the verdict matches on, and the size (the job's
  timeout scales with it). `give_up: true` names a reason and ends the row
  `false` without a read.
  """
  @spec job(Attachment.t() | map(), keyword()) :: Oban.Job.changeset()
  def job(row, opts \\ []) do
    row
    |> job_args()
    |> then(fn args -> if opts[:give_up], do: Map.put(args, "give_up", true), else: args end)
    |> VerifyAttachment.new(queue: queue_for(row))
  end

  @doc """
  Queues a recheck of `row` against `version` of its object: when those bytes
  are the row's own, it is pinned to them, marked verified and announced with
  a fresh seq. Until then it stays as it is, so a file that is served stays
  served. The last priority: a file waiting for its first verdict goes first.
  A release without rechecks finds no pending row for the job and drops it;
  the next daily `ReconcileAttachmentBlobs` queues it again.
  """
  @spec queue_recheck(
          %{
            required(:encryption_version) => Format.version(),
            required(:storage_version_id) => String.t() | nil,
            optional(atom()) => term()
          },
          String.t()
        ) :: :ok
  def queue_recheck(row, version) when is_binary(version) do
    {:ok, _job} =
      %{row | storage_version_id: version}
      |> job_args()
      |> Map.put("pinned_version_id", row.storage_version_id)
      |> VerifyAttachment.new(queue: queue_for(row), priority: 9)
      |> Oban.insert()

    :ok
  end

  defp job_args(row) do
    %{
      "user_id" => row.user_id,
      "attachment_id" => row.id,
      "storage_key" => row.storage_key,
      "storage_version_id" => row.storage_version_id,
      "content_hash" => row.content_hash,
      "size_bytes" => row.size_bytes
    }
  end

  @doc """
  One verify run for job `args`: `:ok` once decided (or once the row
  version it was enqueued for is gone or already decided),
  `{:snooze, reason}` when the key does not unwrap or a rotation holds the
  user, `{:error, reason}` on a storage error (the job retries).
  """
  @spec run(map()) ::
          :ok
          | {:snooze, :rotation_in_progress | :unwrap_failed}
          | {:error, {:storage, String.t()}}
  def run(%{"pinned_version_id" => pinned, "user_id" => user_id} = args) do
    row = row_version_query(user_id, %{args | "storage_version_id" => pinned})
    live = where(row, [a], is_nil(a.deleted_at))

    with %Attachment{} = att <- Repo.with_tenant!(user_id, fn -> Repo.one(live) end),
         %{} = user <- Accounts.get_user(user_id) do
      recheck(user, att, args["storage_version_id"], RotationGate.dek_version(user_id))
    else
      # The row left that key or that pin, or was deleted.
      _ -> :ok
    end
  end

  def run(%{"user_id" => user_id, "attachment_id" => _} = args) do
    with %Attachment{} = att <- pending_row(user_id, args),
         %{} = user <- Accounts.get_user(user_id) do
      # A format this release does not know raises before any verdict: the
      # job errors and retries rather than deciding bytes it cannot read.
      _ = Format.version!(att)
      # The version this run hashes under; the verdict re-checks it under
      # the users row lock, so a rotation in between snoozes the job.
      current = RotationGate.dek_version(user_id)

      cond do
        # An older release rewrote the row after this write (a rollback): its
        # bytes are that release's own server-sealed write, which needs no
        # read-back. Settled as verified, so the row stops answering 503 and
        # stops holding off a rotation (#2902 review, carry-in (b)).
        Attachments.rewritten_by_older_release?(att) ->
          verdict(user, att, current, true, nil)

        # Defensive (spec M-4): RotationLock.acquire/2 waits for pending
        # rows, so this needs a rotation that ran past the drain cap, or an
        # operator re-verify of an old row. The hash was never confirmed
        # under its own key and no longer can be.
        att.content_hash_key_version != current ->
          verdict(user, att, current, false, :needs_reupload)

        args["give_up"] ->
          verdict(user, att, current, false, give_up_reason(att))

        true ->
          check(user, att, current)
      end
    else
      # No such row version pending: the write moved on, it was decided, or
      # AttachmentBlobGC cleared a tombstone's key. Nothing to do.
      _ -> :ok
    end
  end

  defp check(user, att, dek_version) do
    case read_back(user, att) do
      {:ok, hash} when hash == att.content_hash ->
        verdict(user, att, dek_version, true, nil)

      {:ok, _other} ->
        verdict(user, att, dek_version, false, :hash_mismatch)

      # A segment, a v3 index or a v3 decode (a bomb, a shifted index)
      # that does not open: a real verdict.
      {:error, :segment_corrupt} ->
        verdict(user, att, dek_version, false, :open_failed)

      undecided ->
        undecided(undecided)
    end
  end

  # Are `version`'s bytes the ones sealed for `att`? Every segment opening
  # under the row's file key says so: the key is made for one write, and each
  # segment is bound to that write and its place in it. The hash is compared
  # too when it can be recomputed; when it cannot (a rotation since, or a v1
  # hash), only a row that was verified before passes without it.
  defp recheck(user, att, version, dek_version) do
    hashable? = att.content_hash_version == 2 and att.content_hash_key_version == dek_version

    if hashable? or Attachments.servable(att) == :ok do
      case read_back(user, %{att | storage_version_id: version}) do
        {:ok, hash} when not hashable? or hash == att.content_hash ->
          verdict(user, att, dek_version, true, nil, recheck: version)

        {:ok, _other} ->
          not_its_bytes(user, att, dek_version, :hash_mismatch)

        {:error, :segment_corrupt} ->
          not_its_bytes(user, att, dek_version, :open_failed)

        # That version is gone; the next daily run looks again.
        {:error, {:storage, :not_found}} ->
          :ok

        undecided ->
          undecided(undecided)
      end
    else
      not_its_bytes(user, att, dek_version, :needs_reupload)
    end
  end

  # A row given up as `s3_missing` takes the real reason, which also ends its
  # daily recheck. Any other row keeps its state: its pinned version may still
  # hold the right bytes.
  defp not_its_bytes(user, %{verified: false, verify_failure: :s3_missing} = att, dek, reason),
    do: verdict(user, att, dek, false, reason, recheck: nil)

  defp not_its_bytes(user, att, _dek_version, reason) do
    Logger.error(
      "current attachment version does not hold its row's bytes",
      Metadata.with_category(:error, :sync,
        user_id: user.id,
        attachment_id: att.id,
        reason: reason
      )
    )

    :ok
  end

  defp undecided({:error, {:storage, reason}}),
    do: {:error, {:storage, Metadata.safe_reason(reason)}}

  defp undecided({:snooze, _} = snooze), do: snooze

  # The content hash of the version `att` names, every segment opened.
  defp read_back(user, att) do
    user = Crypto.fresh_user(user)

    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, file_key} <- unwrap(att, dek),
         {:ok, content_key} <- Crypto.dek_content_hash_key(user) do
      with {:ok, digest} <-
             Attachments.read_back_digest(Attachments.stored_object(att), file_key,
               concurrency: @read_concurrency,
               exact: true
             ),
           do: {:ok, Attachments.content_hash(content_key, digest)}
    else
      # Never a verdict: a key that does not unwrap is a key problem (a
      # rotation mid-flight, a provider outage), not a sealing fault.
      _ -> {:snooze, :unwrap_failed}
    end
  end

  defp unwrap(att, dek) do
    case Engram.Attachments.SegmentedCipher.unwrap_key(
           att.wrapped_file_key,
           att.file_key_nonce,
           dek,
           att.id
         ) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, :unwrap_failed}
    end
  end

  # One best-effort probe of the pinned version names the reason; a failed
  # probe is `retries_exhausted`, so a give-up never waits on S3. The repo's
  # one presence check (`Storage.presence/3`), pinned to the row's version.
  defp give_up_reason(att) do
    task =
      Task.async(fn ->
        Storage.presence(att.storage_key, Storage.adapter(), att.storage_version_id)
      end)

    case Task.yield(task, @probe_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, :missing} -> :s3_missing
      {:ok, {:error, {:http_error, 403, _}}} -> :s3_forbidden
      _ -> :retries_exhausted
    end
  end

  @doc false
  # The row version `args` was enqueued for, while still pending: id, key,
  # version and hash all match and `verified IS NULL`. Live or tombstone.
  def pending_row(user_id, args) do
    Repo.with_tenant!(user_id, fn ->
      Repo.one(version_query(user_id, args))
    end)
  end

  defp version_query(user_id, args),
    do: where(row_version_query(user_id, args), [a], is_nil(a.verified))

  # The live row version `att` in the state it was read in: a recheck decides
  # nothing for a row that was decided, or went pending, meanwhile.
  defp recheck_query(user_id, args, att) do
    from(a in row_version_query(user_id, args),
      where: is_nil(a.deleted_at),
      where: fragment("? IS NOT DISTINCT FROM ?", a.verified, type(^att.verified, a.verified)),
      where:
        fragment(
          "? IS NOT DISTINCT FROM ?",
          a.verify_failure,
          type(^att.verify_failure, a.verify_failure)
        )
    )
  end

  defp row_version_query(user_id, args) do
    version = args["storage_version_id"]

    from(a in Attachment,
      where:
        a.user_id == ^user_id and a.id == ^args["attachment_id"] and
          a.storage_key == ^args["storage_key"] and a.content_hash == ^args["content_hash"]
    )
    |> then(fn q ->
      if is_nil(version),
        do: where(q, [a], is_nil(a.storage_version_id)),
        else: where(q, [a], a.storage_version_id == ^version)
    end)
  end

  @doc """
  Commits a verdict on the pending row version `att` and announces it.

  One transaction with one locked read, in the writers' lock order: the
  vault row (`lock_seq!`), the users row `FOR SHARE` through the rotation
  gate at `dek_version`, then the attachment row `FOR UPDATE` (matched on
  its version and `verified IS NULL`, any `deleted_at`). A live row takes a
  new seq and, after commit, one upsert (`blob_missing: true` on `false`);
  a tombstone takes the verdict with no seq and no event. A row no longer
  pending ends the job with no write.

  `recheck: version` decides a live row still in the state `att` was read in
  instead, and pins it to `version` (nil: leaves its pin).
  """
  @spec verdict(map(), Attachment.t(), integer(), boolean(), atom() | nil, keyword()) ::
          :ok | {:snooze, :rotation_in_progress}
  def verdict(user, %Attachment{} = att, dek_version, verified, reason, opts \\ []) do
    args = %{
      "attachment_id" => att.id,
      "storage_key" => att.storage_key,
      "storage_version_id" => att.storage_version_id,
      "content_hash" => att.content_hash
    }

    set = verdict_set(verified, reason)

    {query, set} =
      case Keyword.fetch(opts, :recheck) do
        {:ok, version} ->
          pin = if version, do: Attachments.pin_columns(att.storage_key, version), else: []
          {recheck_query(user.id, args, att), set ++ pin}

        :error ->
          {version_query(user.id, args), set}
      end

    SeqGate.with_vault(att.vault_id, fn ->
      Repo.shed_on_bound(fn ->
        Repo.transaction(fn ->
          :ok = Repo.with_tenant!(user.id, fn -> Engram.Vaults.lock_seq!(att.vault_id) end)

          case Attachments.rotation_gate(user, dek_version) do
            :ok -> decide(user, query, set)
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      end)
    end)
    |> case do
      {:ok, {:live, row}} ->
        log_verdict(row, verified, reason)
        Attachments.announce_verdict(user, row)

      {:ok, decided} when decided in [:tombstone, :gone] ->
        :ok

      {:error, :rotation_in_progress} ->
        {:snooze, :rotation_in_progress}
    end
  end

  defp decide(user, query, set) do
    Repo.with_tenant!(user.id, fn ->
      case Repo.one(lock(query, "FOR UPDATE")) do
        nil ->
          :gone

        %Attachment{deleted_at: nil} = row ->
          now = DateTime.utc_now(:second)
          seq = Engram.Vaults.next_seq!(row.vault_id)
          set = set ++ [seq: seq, updated_at: now]
          {1, _} = Repo.update_all(from(a in Attachment, where: a.id == ^row.id), set: set)
          {:live, struct(row, set)}

        # Deleted during the verify window: decided silently. An upsert for
        # a deleted path would make every device fail to apply it, and a
        # `blob_missing` could make the uploader heal the file back.
        %Attachment{} = row ->
          {1, _} = Repo.update_all(from(a in Attachment, where: a.id == ^row.id), set: set)
          :tombstone
      end
    end)
  end

  @doc false
  # The verify columns of a decided row (also `Attachments.pin_version/5`).
  def verdict_set(verified, reason),
    do: [verified: verified, verify_failure: reason, verify_requested_at: nil]

  defp log_verdict(_row, true, _reason), do: :ok

  defp log_verdict(row, false, reason) do
    :telemetry.execute([:engram, :attachments, :verify_failed], %{count: 1}, %{reason: reason})

    Logger.warning(
      "attachment verify failed",
      Metadata.with_category(:warning, :sync,
        user_id: row.user_id,
        attachment_id: row.id,
        reason: reason
      )
    )
  end

  # -- Sweep ----------------------------------------------------------------

  # Every query below repeats this predicate in full: Postgres uses the
  # partial index `attachments_verify_pending_requested` only when the WHERE
  # implies it.
  @pending_sql "verified IS NULL AND storage_key IS NOT NULL"

  @doc false
  def oldest_pending_sql,
    do: """
    SELECT extract(epoch FROM $1::timestamptz - min(verify_requested_at))::bigint
    FROM attachments WHERE #{@pending_sql} AND deleted_at IS NULL
    """

  @doc false
  def stuck_page_sql,
    do: """
    SELECT id, user_id, storage_key, storage_version_id, content_hash, size_bytes,
           verify_reenqueues, verify_requested_at, encryption_version
    FROM attachments
    WHERE #{@pending_sql} AND verify_requested_at < $1
      AND (verify_requested_at, id) > ($2, $3)
    ORDER BY verify_requested_at, id
    LIMIT #{@page}
    """

  @doc """
  The sweep (`Engram.Workers.VerifyAttachmentSweep`), as the maintenance
  role across tenants:

    1. the age of the oldest LIVE pending row, emitted as
       `[:engram, :attachments, :verify_pending]` and logged as an error
       past `stuck_after_seconds/0`;
    2. every pending row (live or tombstone: a pending tombstone blocks a
       rotation) older than that gets a job, one `Oban.insert/1` per row
       on the app pool (`insert_all` skips the unique check). A row at
       `give_up_after/0` counted re-enqueues gets a give-up job. Per page,
       the rows whose insert was not a unique conflict get one counter
       update. Pages of #{@page} until none are left or #{div(@budget_ms, 1000)} s
       are spent; the next run continues.
  """
  @spec sweep(DateTime.t()) :: %{oldest_age_s: non_neg_integer(), enqueued: non_neg_integer()}
  def sweep(now \\ DateTime.utc_now()) do
    repo = Repo.maintenance()
    %{rows: [[oldest]]} = repo.query!(oldest_pending_sql(), [now])
    oldest = oldest || 0

    :telemetry.execute([:engram, :attachments, :verify_pending], %{oldest_age_s: oldest}, %{})

    if oldest > @stuck_after_s do
      Logger.error(
        "attachment verify stalled: oldest pending row is #{oldest} s old",
        Metadata.with_category(:error, :oban, oldest_age_s: oldest)
      )
    end

    cutoff = DateTime.add(now, -@stuck_after_s, :second)
    deadline = System.monotonic_time(:millisecond) + @budget_ms

    enqueued =
      reenqueue_pages(repo, cutoff, {~U[1970-01-01 00:00:00.000000Z], <<0::128>>}, deadline, 0)

    %{oldest_age_s: oldest, enqueued: enqueued}
  end

  defp reenqueue_pages(repo, cutoff, {after_at, after_id}, deadline, total) do
    %{rows: rows} = repo.query!(stuck_page_sql(), [cutoff, after_at, after_id])
    counted = reenqueue(repo, Enum.map(rows, &stuck_row/1))
    total = total + counted

    cond do
      length(rows) < @page ->
        total

      System.monotonic_time(:millisecond) >= deadline ->
        total

      true ->
        [id, _user, _key, _v, _h, _s, _n, at, _format] = List.last(rows)
        reenqueue_pages(repo, cutoff, {at, id}, deadline, total)
    end
  end

  defp stuck_row([id, user_id, key, version, hash, size, reenqueues, _at, format]) do
    %{
      encryption_version: format,
      id: Ecto.UUID.load!(id),
      user_id: Ecto.UUID.load!(user_id),
      storage_key: key,
      storage_version_id: version,
      content_hash: hash,
      size_bytes: size,
      verify_reenqueues: reenqueues
    }
  end

  defp reenqueue(_repo, []), do: 0

  defp reenqueue(repo, rows) do
    {rows, unknown} = Enum.split_with(rows, &Format.known?(&1.encryption_version))
    log_unknown_formats(unknown)

    inserted =
      for row <- rows,
          {:ok, %Oban.Job{conflict?: false}} <-
            [Oban.insert(job(row, give_up: row.verify_reenqueues >= @give_up_after))],
          do: row

    _ = count_reenqueues(repo, inserted)
    length(inserted)
  end

  # A row a newer release wrote in a format this one cannot read is left
  # pending (never a verdict); the stuck alert keeps it visible, and the
  # sweep goes on with every other row.
  defp log_unknown_formats([]), do: :ok

  defp log_unknown_formats(rows) do
    Logger.error(
      "attachment verify sweep skipped rows of an unknown format",
      Metadata.with_category(:error, :oban, total_count: length(rows))
    )
  end

  # One statement per page. Matching `storage_key` keeps a newer write
  # (counter reset to 0) from inheriting this version's count, and
  # `verified IS NULL` keeps a just-decided row from going pending again.
  defp count_reenqueues(_repo, []), do: :ok

  defp count_reenqueues(repo, rows) do
    repo.query!(
      """
      UPDATE attachments a
      SET verify_reenqueues = a.verify_reenqueues + 1, verify_requested_at = now()
      FROM unnest($1::uuid[], $2::text[]) AS v(id, key)
      WHERE a.id = v.id AND a.storage_key = v.key AND a.verified IS NULL
      """,
      [Enum.map(rows, &Ecto.UUID.dump!(&1.id)), Enum.map(rows, & &1.storage_key)]
    )

    :ok
  end

  # -- Operator re-verify -----------------------------------------------------

  @doc """
  Sets failed rows pending again with a fresh job, after the cause of a
  give-up is fixed (a missing IAM permission, an S3 outage). `target` is
  `{:attachment, id}` or `{:user, user_id}`; only live `false` rows whose
  `verify_failure` is in `opts[:reasons]` (default the give-up reasons)
  match. `force: true` also takes the real verdicts `open_failed` and
  `hash_mismatch`.

  Refused with `{:error, :rotation_in_progress}` while a rotation holds the
  user. Per row, in the verdict's lock order: a row whose hash key version
  is current goes pending (`verified = nil`, counter 0, a job in the same
  transaction; no seq, no event: a pending row is not announced, its
  verdict is). A row whose key version moved on stays `false` with
  `needs_reupload` (no seq, no event): its uploader must re-upload it.

  `{:ok, %{requeued: ids, needs_reupload: ids}}`.
  """
  @spec reverify({:attachment, Ecto.UUID.t()} | {:user, Ecto.UUID.t()}, keyword()) ::
          {:ok, %{requeued: [Ecto.UUID.t()], needs_reupload: [Ecto.UUID.t()]}}
          | {:error, :rotation_in_progress | :not_found | :tenancy_unsafe}
  def reverify(target, opts \\ []) do
    reasons =
      Keyword.get(opts, :reasons, @give_up_reasons) ++
        if(opts[:force], do: @verdict_reasons, else: [])

    with {:ok, user_id} <- target_user(target),
         :ok <- RotationGate.check(user_id) |> gate_result(),
         %{} = user <- Accounts.get_user(user_id) || {:error, :not_found} do
      current = RotationGate.dek_version(user_id)

      user
      |> failed_rows(target, reasons)
      |> Enum.reduce_while({:ok, %{requeued: [], needs_reupload: []}}, fn row, {:ok, acc} ->
        case reverify_row(user, row, reasons, current) do
          {:ok, :requeued} ->
            {:cont, {:ok, Map.update!(acc, :requeued, &[row.id | &1])}}

          {:ok, :needs_reupload} ->
            {:cont, {:ok, Map.update!(acc, :needs_reupload, &[row.id | &1])}}

          {:ok, :skipped} ->
            {:cont, {:ok, acc}}

          {:error, _} = err ->
            {:halt, err}
        end
      end)
    end
  end

  defp gate_result(:ok), do: :ok
  defp gate_result({:error, _}), do: {:error, :rotation_in_progress}

  # The owning user of one attachment is read across tenants (an operator
  # names a row, not its owner), as `Engram.Workers.AccountExport` reads an
  # export's owner. Where RLS is enforced and no maintenance pool exists that
  # read returns nil, which would look like "no such row".
  defp target_user({:user, user_id}), do: {:ok, user_id}

  defp target_user({:attachment, id}) do
    if Repo.tenancy_unsafe?() do
      {:error, :tenancy_unsafe}
    else
      Repo.cross_tenant(fn ->
        Repo.maintenance().one(from(a in Attachment, where: a.id == ^id, select: a.user_id))
      end)
      |> case do
        nil -> {:error, :not_found}
        user_id -> {:ok, user_id}
      end
    end
  end

  defp failed_rows(user, target, reasons) do
    Repo.with_tenant!(user.id, fn ->
      from(a in Attachment,
        where:
          a.user_id == ^user.id and is_nil(a.deleted_at) and a.verified == false and
            a.verify_failure in ^reasons,
        select: struct(a, [:id, :user_id, :vault_id])
      )
      |> then(fn q ->
        case target do
          {:attachment, id} -> where(q, [a], a.id == ^id)
          {:user, _} -> q
        end
      end)
      |> Repo.all()
    end)
  end

  defp reverify_row(user, row, reasons, current) do
    SeqGate.with_vault(row.vault_id, fn ->
      Repo.shed_on_bound(fn ->
        Repo.transaction(fn ->
          :ok = Repo.with_tenant!(user.id, fn -> Engram.Vaults.lock_seq!(row.vault_id) end)

          case Attachments.rotation_gate(user, current) do
            :ok -> requeue(user, row, reasons, current)
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      end)
    end)
  end

  defp requeue(user, row, reasons, current) do
    Repo.with_tenant!(user.id, fn ->
      locked =
        Repo.one(
          from(a in Attachments.scoped_live(user, row.vault_id),
            where: a.id == ^row.id and a.verified == false and a.verify_failure in ^reasons,
            lock: "FOR UPDATE"
          )
        )

      case locked do
        # A heal or another operator got there first.
        nil ->
          :skipped

        %Attachment{content_hash_key_version: ^current} = att ->
          set = [
            verified: nil,
            verify_failure: nil,
            verify_reenqueues: 0,
            verify_requested_at: DateTime.utc_now()
          ]

          {1, _} = Repo.update_all(from(a in Attachment, where: a.id == ^att.id), set: set)
          {:ok, _} = Oban.insert(job(struct(att, set)))
          :requeued

        # Never re-verified across a key version (the stale-key rule).
        %Attachment{} = att ->
          {1, _} =
            Repo.update_all(from(a in Attachment, where: a.id == ^att.id),
              set: [verify_failure: :needs_reupload]
            )

          :needs_reupload
      end
    end)
  end
end
