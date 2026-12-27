defmodule Engram.PromEx.Reliability do
  @moduledoc """
  PromEx plugin for cross-cutting incident counters — the signals an on-call
  alert should key on. Subscribes to in-house telemetry the bundled plugins
  don't cover and puts it on the scraped `/metrics` endpoint (the same events
  also feed LiveDashboard via `EngramWeb.Telemetry`, but that is not scraped).

  Events + metrics:

    * `[:engram, :auth, :rejected]` → `..._auth_rejected_total`, tags
      `[:reason, :source]` — every auth failure across the HTTP plug and the
      WebSocket connect path. Alert on rate spikes; `reason` names the variant
      (`claim_invalid:exp`, `invalid_azp`, `could_not_reach_jwks_url`).
    * `[:engram, :auth, :device_refresh_repeat]` →
      `..._auth_device_refresh_repeat_total`, tags `[:leeway]`: a plugin asked
      again for a rotation whose reply it lost (#3236). `past` would have been
      a sign-out before; not a fault.
    * `[:engram, :auth, :refresh_window_reuse]` →
      `..._auth_refresh_window_reuse_total`, tags `[:path, :successor]`: a
      rotated refresh token used again inside the 30 s window (#2211).
    * `[:engram, :auth, :refresh_side_by_side]` →
      `..._auth_refresh_side_by_side_total`, tags `[:path]`: a live token
      rotated while a newer one of its sign-in is live (#2211).
    * `[:engram, :repo, :tenant_guard_violation]` → `..._tenant_guard_violation_total`,
      tags `[:table]` — a tenant-scoped query run with no scope. Any non-zero
      value is a bug; this is the multi-tenant isolation tripwire.
    * `[:engram, :repo, :tenant_check_skipped]` → `..._tenant_check_skipped_total`,
      tags `[:table]` — honored `skip_tenant_check` bypasses; a baseline to
      alert on rate changes (an accidental skip on a request path).
    * `[:engram, :embed, :failed]` → `..._embed_failed_total`, tags
      `[:error_kind, :status]` — per-attempt embed failures, visible before the
      terminal Oban discard.
    * `[:engram, :embed, :crash_guard_snooze]` →
      `..._embed_crash_guard_snooze_total`, tags `[:reason]` — EmbedNote
      attempts snoozed 60 s by another attempt's live dead-man stamp. Repeat
      snoozes on one note are a stamp nobody released (#2449).
    * `[:engram, :oban, :discarded]` → `..._oban_discarded_total`, tags
      `[:worker, :queue, :error_kind]` — jobs dropped after max_attempts.
    * `[:engram, :oban, :timeout]` → `..._oban_timeout_total`, tags
      `[:worker, :queue]` — jobs killed by their worker `timeout/1` on ANY
      attempt, not just the last. This is the leading indicator for the
      2026-08-28 stall class (#1496): a queue whose slots are being held by
      wedged jobs shows a rising timeout rate long before anything is
      discarded, and occupancy metrics show nothing at all — `executing` sits
      pinned at the limit and looks maximally healthy. Alert on the rate.
    * `[:engram, :attachments, :reconcile_unavailable]` →
      `..._attachment_reconcile_unavailable_total`, tags `[:reason]`
      (`access_denied`, `not_implemented`, `unsupported`, `versioning_off`) —
      a reconcile job that found bucket versions unavailable (#2159). A
      configuration state on self-host and staging, not an error; on prod it
      means the IAM grant is missing.
    * `[:engram, :attachments, :verify_failed]` →
      `..._attachment_verify_failed_total`, tags `[:reason]` — a direct
      upload's read-back ended the row unverified (#2896).
    * `[:engram, :attachments, :verify_pending]` →
      `..._attachment_verify_oldest_pending_age_seconds` — the oldest live
      row still waiting on its read-back, set by each verify sweep. Past
      4500 s (75 min) the verify chain is stuck.
    * `[:engram, :attachments, :verify_v3_lane]` (polled every 30 s,
      `Engram.Attachments.VerifyLane.refresh/0`) →
      `..._attachment_verify_v3_lane_wait_seconds`: how long the oldest
      `available` job in queue `attachment_verify_v3` has waited (0 when
      none). Past 1200 s (20 min) start's backpressure failed to drain the
      lane (attachments v3 spec section 6); an `executing` or backing-off
      job never counts. Every node reports the same DB value: aggregate
      with `max`.
    * `[:engram, :attachments, :direct_start]` →
      `..._attachment_direct_start_files_total`, tags `[:format, :mime_class,
      :result, :kind]` (`result`: `ok`, `refused`, or why a v3 file was sent
      back to v2: `flag`, `backpressure`, `budget`; `kind`: `staged` or
      `client`). With `kind="staged"`, `backpressure` also counts small
      starts answered `503 sealing_busy`: queue `attachment_seal_small` is
      not drained, which the v3 lane gauge above does not show; and
      `[:engram, :attachments, :direct_complete]` →
      `..._attachment_direct_complete_plaintext_bytes_total` and
      `..._attachment_direct_complete_sealed_bytes_total`, tags `[:format,
      :mime_class]`: the v3 saving by mime class (spec section 11). No user,
      no path; `mime_class` is one of 7 values.
    * `[:engram, :attachments, :staged_seal]` →
      `..._attachment_staged_seal_total` (and `_plaintext_bytes_total`,
      `_sealed_bytes_total`), tags `[:result, :mime_class]`: each staged
      (MCP) upload's seal outcome (`committed`, `adopted`, `superseded`,
      `hash_mismatch`, `staging_expired`, `failed`, ...); spec 2026-12-18
      section 11. `[:engram, :attachments, :staged_cleanup_failed]` →
      `..._attachment_staged_cleanup_failed_total`, tags `[:step]`: a staging
      plaintext delete failed; alert on any increase.
      `[:engram, :attachments, :staged_plaintext_age]` →
      `..._attachment_staged_plaintext_age_seconds`: the oldest session whose
      plaintext may still be in the staging bucket, set by the hourly expiry
      sweep; alert past 7200 s (2 h), the plaintext-exposure alarm.
    * `[:engram, :attachments, :download_target]` →
      `..._attachment_download_target_total`, tags `[:result]`: each MCP
      download answer (`ready`, `preparing`, or why the server route was
      named: `disabled`, `empty`, `too_large`, `unverified`, `budget`,
      `behind`, `gone`, `failed`); spec 2026-12-24. `[:engram, :attachments, :download_copy]` →
      `..._attachment_download_copy_total` and `_bytes_total`, tags
      `[:result]` (`ready`, `stale`, `failed`).
      `[:engram, :attachments, :download_copy_deleted]` →
      `..._attachment_download_copy_lifetime_seconds`: how long a decrypted
      copy existed; past 4500 s its delete was late.
      `[:engram, :attachments, :download_copy_age]` →
      `..._attachment_download_copy_age_seconds`: the oldest copy whose bytes
      may still exist, set by the hourly sweep; alert past 7200 s.
    * `[:engram, :abuse, :inactivity_sweep_failed]` →
      `..._inactivity_sweep_failed_total`, tags `[:step, :kind]` — one user's
      step in the daily inactivity sweep raised, exited, threw or returned an
      error, and the sweep moved on (`step`: `warning_60`, `warning_80`,
      `soft_delete`, `hard_delete`; `kind`: `error`, `exit`, `throw`, or
      `refused` for the last-admin guard). A failing user is retried only on
      the next daily run, so a non-zero rate that persists is a stuck
      account. Alert on everything except `kind="refused"`, which is an
      expected daily repeat, not a fault.
    * `[:engram, :client_logs, :dropped]` →
      `..._client_logs_dropped_lines_total`, tags `[:reason, :level]` — client
      log lines `POST /api/logs` accepted but did not store. `reason`:
      `filtered` (`Engram.Logs.PersistPolicy`, SaaS only) or `over_budget`
      (the per-device line budget; a batch refused because the budget was
      already spent counts all its lines, unfiltered). `level` is bounded by
      `PersistPolicy.metric_level/1`. A rising `over_budget` rate is a client
      stuck in a log loop.
    * `[:engram, :client_lock, :change]` → `..._client_lock_change_total`, tags
      `[:action]` (`lock_plugin_version`, `lift_plugin_lock`, `quarantine_user`,
      `lift_quarantine`) — an operator changed a plugin-version lock or a user
      quarantine (`Engram.Admin.ClientLocks`). Any non-zero is a human action.
    * `[:engram, :fanout_pacer, :drain]` → `..._fanout_pacer_queue_depth`,
      `..._fanout_pacer_queued`, `..._fanout_pacer_topics` (#1004) — the
      vault-channel pacer's cold-queue state, sampled on every drain tick.
      Untagged **on purpose**: the event's natural dimension is the topic,
      which is per-vault and therefore unbounded cardinality.

      `queue_depth` (deepest single vault) is the one to alert on — a genesis
      flood of one large vault is the failure this pacer exists to absorb, and
      a total across vaults would hide it. These are `last_value` gauges, not
      counters: depth is a level, and a rate over it is meaningless.

      No separate drain-lag series. Lag is derivable — the drain loop is a
      fixed `fanout_drain_batch` every `fanout_drain_interval_ms`, so
      `depth / batch * interval` is the wait at the back of the queue, and a
      pacer that stalls outright stops emitting rather than reporting a low
      number. Measuring per-frame lag would mean timestamping every queued
      frame for a number Grafana can already compute.

  Cardinality contract: only the bounded tags above. NEVER user_id, vault_id,
  note_id, tenant_id, or job_id — those would explode the series count.
  """

  use PromEx.Plugin

  alias Engram.Attachments.DownloadCopies
  alias Engram.Attachments.Seal
  alias Engram.PromEx.Buckets
  alias Engram.PromEx.Reliability.{CopyLifetimeBuckets, UploadBytesBuckets, UploadMsBuckets}
  alias Engram.Workers.AttachmentUploadExpiry

  @fanout_drain_event [:engram, :fanout_pacer, :drain]

  @impl true
  def polling_metrics(opts) do
    metric_prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :reliability)

    Polling.build(
      :engram_reliability_polling_metrics,
      Keyword.get(opts, :verify_lane_poll_rate, 30_000),
      {__MODULE__, :execute_verify_lane_metrics, []},
      [
        last_value(
          metric_prefix ++ [:attachment_verify_v3_lane_wait_seconds],
          event_name: Engram.Attachments.VerifyLane.gauge_event(),
          measurement: :wait_s,
          description:
            "Wait of the oldest available v3 verify or seal job, seconds. Same DB value on every node: max."
        )
      ]
    )
  end

  @doc """
  Polled: refreshes this node's v3 verify lane reading (start's
  backpressure) and emits its wait gauge. Off where `:verify_lane_poll` is
  false (the test suite: no sandbox owner for a poller's query).
  """
  @spec execute_verify_lane_metrics() :: :ok
  def execute_verify_lane_metrics do
    _ =
      if Application.get_env(:engram, :verify_lane_poll, true) do
        Engram.PromEx.SafePoll.run("verify_v3_lane", &Engram.Attachments.VerifyLane.refresh/0)
      end

    :ok
  end

  @impl true
  def event_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :reliability)

    Event.build(
      :engram_reliability_event_metrics,
      [
        counter(
          metric_prefix ++ [:auth, :rejected, :total],
          event_name: [:engram, :auth, :rejected],
          description: "Auth rejections by reason + source (http | socket).",
          tags: [:reason, :source]
        ),
        counter(
          metric_prefix ++ [:auth, :device_refresh_repeat, :total],
          event_name: [:engram, :auth, :device_refresh_repeat],
          description: "Device refreshes repeated after a lost reply, by leeway (inside | past).",
          tags: [:leeway]
        ),
        counter(
          metric_prefix ++ [:auth, :refresh_window_reuse, :total],
          event_name: [:engram, :auth, :refresh_window_reuse],
          description:
            "Rotated refresh tokens used again inside the window, by path " <>
              "(device | local) and whether a newer token of the sign-in was used.",
          tags: [:path, :successor]
        ),
        counter(
          metric_prefix ++ [:auth, :refresh_side_by_side, :total],
          event_name: [:engram, :auth, :refresh_side_by_side],
          description: "Refreshes while a newer token of the same sign-in is live, by path.",
          tags: [:path]
        ),
        sum(
          metric_prefix ++ [:bookkeeping, :drift, :total],
          event_name: [:engram, :bookkeeping, :drift],
          measurement: :count,
          # `sum`, not `counter`: a counter adds 1 per event and ignores the
          # measurement, and the canary emits every invariant every run (zeros
          # included), so a counter would climb hourly on clean data.
          description:
            "Sampled rows whose database-kept bookkeeping disagrees (Bookkeeping.Canary), " <>
              "by invariant. Any increase is systematic drift: a disabled trigger or a bad deploy.",
          tags: [:invariant]
        ),
        sum(
          metric_prefix ++ [:bookkeeping, :canary_rows, :total],
          event_name: [:engram, :bookkeeping, :canary_rows],
          measurement: :count,
          description: "Rows the bookkeeping canary checked.",
          tags: []
        ),
        last_value(
          metric_prefix ++ [:bookkeeping, :canary, :last_run_unix],
          event_name: [:engram, :bookkeeping, :canary_ran],
          measurement: :unix,
          description:
            "Unix time the bookkeeping canary last finished (dead-man: alert when " <>
              "time() minus this exceeds 3 h, or it is absent).",
          tags: []
        ),
        counter(
          metric_prefix ++ [:tenant_guard_violation, :total],
          event_name: [:engram, :repo, :tenant_guard_violation],
          description: "Tenant-scoped queries run with no tenant context (isolation tripwire).",
          tags: [:table]
        ),
        counter(
          metric_prefix ++ [:tenant_check_skipped, :total],
          event_name: [:engram, :repo, :tenant_check_skipped],
          description: "Honored skip_tenant_check bypasses on a tenant table.",
          tags: [:table]
        ),
        # Both of these fire once per boot, from Engram.Repo.TenancyGuard.
        # Prometheus, not Loki: the ONLY environment where they can fire is one
        # whose connecting role is subject to RLS, and Loki alert rules live
        # exclusively under main/envs/prod — whose role bypasses RLS, so the
        # log line there is unreachable. A Logger.error with no alert behind it
        # is not an observable.
        counter(
          metric_prefix ++ [:tenancy_misconfigured, :total],
          event_name: [:engram, :repo, :tenancy_misconfigured],
          description:
            "Boot found RLS enforced with no maintenance pool: cross-tenant sweeps are " <>
              "filtered to zero rows and report success.",
          tags: []
        ),
        counter(
          metric_prefix ++ [:tenancy_unknown, :total],
          event_name: [:engram, :repo, :tenancy_unknown],
          description: "Boot could not determine whether RLS is enforced for this connection.",
          tags: []
        ),
        # Unlike its two neighbours, this one CAN fire on prod — it is the
        # condition where the role's pg_roles attributes and its actual row
        # visibility disagree, which is engram-app/Engram#1726 and which has
        # only ever been observed on prod. A Loki rule would work here; the
        # counter is the durable half either way.
        counter(
          metric_prefix ++ [:tenancy_divergence, :total],
          event_name: [:engram, :repo, :tenancy_divergence],
          description:
            "Boot found the role's RLS attributes and its observed row visibility in " <>
              "disagreement — the deployment is in the state #1726 describes.",
          tags: []
        ),
        counter(
          metric_prefix ++ [:embed, :failed, :total],
          event_name: [:engram, :embed, :failed],
          description: "Per-attempt embed failures by error class + HTTP status.",
          tags: [:error_kind, :status]
        ),
        counter(
          metric_prefix ++ [:embed, :crash_guard_snooze, :total],
          event_name: [:engram, :embed, :crash_guard_snooze],
          description:
            "EmbedNote attempts snoozed by a live crash-guard stamp on the note (#2449).",
          tags: [:reason]
        ),
        counter(
          metric_prefix ++ [:oban, :discarded, :total],
          event_name: [:engram, :oban, :discarded],
          description: "Oban jobs discarded after max_attempts.",
          tags: [:worker, :queue, :error_kind]
        ),
        counter(
          metric_prefix ++ [:attachment_reconcile_unavailable, :total],
          event_name: [:engram, :attachments, :reconcile_unavailable],
          description: "Attachment reconcile runs that found bucket versions unavailable.",
          tags: [:reason]
        ),
        # Direct-to-S3 read-back (#2896, `Engram.Attachments.Verify`). A
        # rising failure rate or a pending age past 75 min (4500 s) pages.
        counter(
          metric_prefix ++ [:attachment_verify_failed, :total],
          event_name: [:engram, :attachments, :verify_failed],
          description: "Attachment read-backs that ended the row unverified, by reason.",
          tags: [:reason]
        ),
        counter(
          metric_prefix ++ [:attachment_direct_start, :files, :total],
          event_name: [:engram, :attachments, :direct_start],
          description:
            "Direct upload start answers per file, by format, mime class, result and kind " <>
              "(client-sealed or staged).",
          tags: [:format, :mime_class, :result, :kind]
        ),
        counter(
          metric_prefix ++ [:attachment_staged_seal, :total],
          event_name: Seal.event(),
          description: "Staged upload seal outcomes, by result and mime class.",
          tags: [:result, :mime_class]
        ),
        sum(
          metric_prefix ++ [:attachment_staged_seal, :plaintext_bytes, :total],
          event_name: Seal.event(),
          measurement: :plaintext_bytes,
          description:
            "Plaintext bytes of staged upload seal outcomes, by result and mime class.",
          tags: [:result, :mime_class]
        ),
        sum(
          metric_prefix ++ [:attachment_staged_seal, :sealed_bytes, :total],
          event_name: Seal.event(),
          measurement: :sealed_bytes,
          description: "Sealed bytes of staged upload seal outcomes, by result and mime class.",
          tags: [:result, :mime_class]
        ),
        counter(
          metric_prefix ++ [:attachment_staged_cleanup_failed, :total],
          event_name: [:engram, :attachments, :staged_cleanup_failed],
          description:
            "Staged upload plaintext deletes that failed (row kept for retry, or inside a " <>
              "vault or account delete), by step. Alert on any increase.",
          tags: [:step]
        ),
        last_value(
          metric_prefix ++ [:attachment_staged_plaintext_age_seconds],
          event_name: AttachmentUploadExpiry.gauge_event(),
          measurement: :age_s,
          description:
            "Age of the oldest staged session whose plaintext may still be in the staging " <>
              "bucket, seconds (hourly). Alert past 7200."
        ),
        counter(
          metric_prefix ++ [:attachment_download_target, :total],
          event_name: DownloadCopies.request_event(),
          description: "MCP download answers: direct, preparing, or why the server route.",
          tags: [:result]
        ),
        counter(
          metric_prefix ++ [:attachment_download_copy, :total],
          event_name: DownloadCopies.outcome_event(),
          description: "Decrypted download copy jobs, by result.",
          tags: [:result]
        ),
        sum(
          metric_prefix ++ [:attachment_download_copy, :bytes, :total],
          event_name: DownloadCopies.outcome_event(),
          measurement: :bytes,
          description: "Plaintext bytes of decrypted download copy jobs, by result.",
          tags: [:result]
        ),
        distribution(
          metric_prefix ++ [:attachment_download_copy_lifetime, :seconds],
          event_name: DownloadCopies.deleted_event(),
          measurement: :age_s,
          description: "How long a decrypted download copy existed before its delete.",
          reporter_options: Buckets.opts(CopyLifetimeBuckets)
        ),
        last_value(
          metric_prefix ++ [:attachment_download_copy_age_seconds],
          event_name: DownloadCopies.age_event(),
          measurement: :age_s,
          description:
            "Age of the oldest decrypted download copy whose bytes may still exist, " <>
              "seconds (hourly). Alert past 7200."
        ),
        sum(
          metric_prefix ++ [:attachment_direct_complete, :plaintext_bytes, :total],
          event_name: [:engram, :attachments, :direct_complete],
          measurement: :plaintext_bytes,
          description: "Plaintext bytes of committed direct uploads, by format and mime class.",
          tags: [:format, :mime_class]
        ),
        sum(
          metric_prefix ++ [:attachment_direct_complete, :sealed_bytes, :total],
          event_name: [:engram, :attachments, :direct_complete],
          measurement: :sealed_bytes,
          description: "Sealed bytes of committed direct uploads, by format and mime class.",
          tags: [:format, :mime_class]
        ),
        last_value(
          metric_prefix ++ [:attachment_verify_oldest_pending_age_seconds],
          event_name: [:engram, :attachments, :verify_pending],
          measurement: :oldest_age_s,
          description: "Age of the oldest live attachment waiting on its read-back, seconds."
        ),
        # POST /api/attachments, from `Attachments.timed_upsert_attachment/3`.
        # No labels on the first four; `status` (ok | error) on the S3 PUT.
        distribution(
          metric_prefix ++ [:attachment_upload, :milliseconds],
          event_name: [:engram, :attachments, :upload],
          measurement: :total,
          description: "Whole attachment upsert time (S3 PUT plus our processing).",
          reporter_options: Buckets.opts(UploadMsBuckets),
          unit: {:native, :millisecond}
        ),
        distribution(
          metric_prefix ++ [:attachment_upload_processing, :milliseconds],
          event_name: [:engram, :attachments, :upload],
          measurement: :processing,
          description: "Attachment upsert time minus S3 PUT time (crypto, Postgres, locks).",
          reporter_options: Buckets.opts(UploadMsBuckets),
          unit: {:native, :millisecond}
        ),
        distribution(
          metric_prefix ++ [:attachment_upload, :bytes],
          event_name: [:engram, :attachments, :upload],
          measurement: :bytes,
          description: "Plaintext size of uploaded attachments.",
          reporter_options: Buckets.opts(UploadBytesBuckets)
        ),
        distribution(
          metric_prefix ++ [:attachment_s3_put, :milliseconds],
          event_name: [:engram, :attachments, :s3_put],
          measurement: :duration,
          description: "Storage PUT time for an attachment blob, by status.",
          reporter_options: Buckets.opts(UploadMsBuckets),
          tags: [:status],
          unit: {:native, :millisecond}
        ),
        counter(
          metric_prefix ++ [:oban, :timeout, :total],
          event_name: [:engram, :oban, :timeout],
          description: "Oban jobs killed by their worker timeout, on any attempt.",
          tags: [:worker, :queue]
        ),
        sum(
          metric_prefix ++ [:client_logs, :dropped, :lines, :total],
          event_name: [:engram, :client_logs, :dropped],
          measurement: :lines,
          description: "Client log lines not stored, by reason (filtered | over_budget) + level.",
          tags: [:reason, :level]
        ),
        counter(
          metric_prefix ++ [:inactivity_sweep_failed, :total],
          event_name: [:engram, :abuse, :inactivity_sweep_failed],
          description: "Inactivity sweep per-user steps that failed, by step + kind.",
          tags: [:step, :kind]
        ),
        counter(
          metric_prefix ++ [:client_lock, :change, :total],
          event_name: [:engram, :client_lock, :change],
          description: "Operator changes to plugin-version locks and user quarantines.",
          tags: [:action]
        ),
        last_value(
          metric_prefix ++ [:fanout_pacer, :queue_depth],
          event_name: @fanout_drain_event,
          measurement: :max_topic_depth,
          description: "Deepest per-vault cold-queue seen at the last pacer drain tick."
        ),
        last_value(
          metric_prefix ++ [:fanout_pacer, :queued],
          event_name: @fanout_drain_event,
          measurement: :queued,
          description: "Total frames queued across all vaults at the last pacer drain tick."
        ),
        last_value(
          metric_prefix ++ [:fanout_pacer, :topics],
          event_name: @fanout_drain_event,
          measurement: :topics,
          description: "Vault topics with a non-empty cold queue at the last pacer drain tick."
        )
      ]
    )
  end
end

defmodule Engram.PromEx.Reliability.UploadMsBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [50, 100, 250, 500, 1_000, 2_500, 10_000]
end

defmodule Engram.PromEx.Reliability.UploadBytesBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [10_000, 100_000, 1_000_000, 5_000_000, 25_000_000, 100_000_000]
end

defmodule Engram.PromEx.Reliability.CopyLifetimeBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [900, 1_800, 4_500, 7_200, 86_400]
end
