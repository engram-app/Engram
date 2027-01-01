# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :engram,
  ecto_repos: [Engram.Repo],
  generators: [timestamp_type: :utc_datetime],
  env: Mix.env()

# Configure the endpoint
config :engram, EngramWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  # Bandit's own 5xx log is `Exception.format/3` of the raw exception, which
  # prints the term a MatchError/KeyError blew up on (params, note content).
  # EngramWeb.RequestExceptionLogger logs the same event sanitized instead.
  http: [http_options: [log_exceptions_with_status_codes: []]],
  render_errors: [
    formats: [json: EngramWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Engram.PubSub,
  live_view: [signing_salt: "tdOwl/mL"]

# WebSocket origin check: false because Obsidian uses app:// scheme which
# Phoenix can't validate. Channel auth (JWT) is the real security boundary.
config :engram, :websocket_check_origin, false

# Client-IP resolution for rate limiting. Default-deny: only trust the
# Cloudflare `CF-Connecting-IP` header where a verified proxy guarantees it
# (prod, which enforces Cloudflare Authenticated Origin Pulls). Dev, test,
# self-host, and staging-fastraid are NOT behind Cloudflare+AOP, so they fall
# back to the raw socket IP. Flipped on in prod via runtime.exs + the
# TRUST_CF_CONNECTING_IP env var. See EngramWeb.RemoteIp.
config :engram, :trust_cf_connecting_ip, false

# PromEx — collects BEAM / Phoenix / Ecto / Oban metrics for the Prom-format
# /metrics endpoint scraped by the Grafana Agent sidecar in prod. We disable
# the bundled metrics_server (we mount via the router with bearer auth) and
# Grafana dashboard uploads (managed via Terraform-as-code, not runtime).
config :engram, Engram.PromEx,
  manual_metrics_start_delay: :no_delay,
  # Overridden per node role in config/runtime.exs — a web node
  # (`ENGRAM_NODE_ROLE=web`, `queues: false`) drops
  # `:oban_queue_poll_metrics` because it cannot observe queue depth and
  # PromEx `last_value` gauges never expire. See Engram.PromEx.drop_metrics_groups/1.
  drop_metrics_groups: [],
  grafana: :disabled,
  metrics_server: :disabled

# Peep, not the default TelemetryMetricsPrometheus.Core: Core's exporter ran a
# regex per series and three String.replace calls per label per bucket line,
# ~12% of app CPU at a 15 s scrape. Differences that matter to emitters and
# dashboards (pinned by Engram.PromEx.StorageTest):
#   * an ABSENT measurement key records 1, so "no sample" must be passed as nil;
#   * a distribution `_sum` adds `round(value)` per sample, so sub-unit values
#     (sub-ms Ecto decode/queue times) under-read their `_sum`;
#   * a value exactly on a bucket boundary lands in the NEXT bucket (`<`, not
#     Prometheus `le` `<=`), which only moves integer-valued histograms.
config :prom_ex, :storage_adapter, PromEx.Storage.Peep

# Compress-then-encrypt for large columns (#1872 R2): notes content/crdt_state,
# vault index state/log, revision blobs (zstd) and attachments (:auto). Format 1
# rows are readable with this off. Kill switch without a release: set the
# ENVELOPE_COMPRESSION=false env var and restart (config/runtime.exs).
config :engram, :envelope_compression, true

# Engram.Vaults.SeqGate: longest a write queues for its vault's gate before it
# sheds with a 429. MUST stay clearly below the Obsidian plugin's per-request
# timeout on the gated routes (`requestTimeoutMs = 15_000`, plugin src/api.ts).
# At or above it, the client aborts first, sees a network error instead of the
# 429, and counts it toward parking the write. Pinned by SeqGateTest.
config :engram, :seq_gate_wait_ms, 10_000

# The same gate's budget for a write that arrives over a CHANNEL (crdt_delete).
# Channel pushes time out at 10s in both clients (phoenix.js default on the web,
# `timeoutMs = 10000` in the plugin), so it must shed well inside that for the
# client to read the retryable `busy` reply instead of a timeout. Pinned by
# SeqGateTest.
config :engram, :seq_gate_channel_wait_ms, 2_000

# Server-side bounds (ms) on a REQUEST's tenant transactions, by route class
# (EngramWeb.Plugs.StatementTimeout -> Engram.Repo.put_db_bounds/1, sent with
# SET LOCAL in the tenant-enter round trip). Background work has none (the
# session keeps lock_timeout 10s, no statement_timeout). A statement past its
# bound sheds (Engram.Repo.ShedError): a lock wait as 429 + retry-after, a
# statement past its bound as 503 with no retry-after (it parks). Never a 500.
#
# Sized from prod Tempo, one normal day (10-30 06:30Z to 10-31 06:30Z), max DB
# span per root, accurate to ~2x (power-of-two buckets), PR 2360 review:
#   * auth_read 3s: GET /vaults, /connections, /billing/usage peak 0.54-1.07s
#     (whole-vault GROUP BY / user-wide SUM, not single rows); /bootstrap
#     0.27-0.54s; p99 10-46 ms. 3s is ~3x the worst bucket.
#   * write 5s: vault + MCP routes; the manifest peaks at 1.07-2.15s, all others
#     0.54s or less. 5s is ~2.3x the manifest. A SeqGate waiter waits in the
#     BEAM holding no connection, so the gate wait does not add to this.
#   * lock 3s: request lock waits get their own code (55P03), shed like the rest.
#   * account_delete 120s (lock 10s): DELETE /api/me runs the account's whole
#     vault cascade (every note, chunk and attachment row) in ONE tenant
#     transaction (Accounts.Lifecycle.do_hard_delete). No prod timing exists:
#     Tempo holds zero DELETE /api/me traces for 10-24..10-31, and the largest
#     account deleted so far held 10,046 notes. So the bound is set for the
#     outlier, not the median: the route is rare enough that one connection
#     held for 2 min costs nothing, and the web client sets no fetch timeout
#     (the ALB idle timeout is 4000s). A user delete keeps its tokens until the
#     cascade commits, so a run past it is retryable by the owner, and the
#     sync socket refuses a deleted account so its plugin cannot queue writes
#     behind the cascade. The route is password-only, so in practice this is
#     self-host: a Clerk (SaaS) account is deleted through the Clerk webhook,
#     which sets no class and so has no statement bound.
#     Vault delete and purge stay on :write: a soft-delete UPDATE and a job.
#
# Routes in no classified scope (/webhooks, /oauth, /api/auth, /api/admin,
# /api/operator, public and .well-known) set no class: no statement_timeout
# and the session's 10s lock_timeout, and they never shed. Classify a new
# route on purpose (EngramWeb.Plugs.StatementTimeout).
config :engram, :request_db_bounds,
  auth_read: 3_000,
  write: 5_000,
  lock: 3_000,
  account_delete: 120_000,
  account_delete_lock: 10_000

# Embedder adapter (overridden per environment)
config :engram, :embedder, Engram.Embedders.Voyage

# Storage adapter — S3-compatible object storage (MinIO local, AWS S3 prod).
config :engram, :storage, Engram.Storage.S3

# Oban job queue (per-env overrides in dev/test/prod configs)
config :engram, Oban,
  # Sanitizes a failed job's stored error; see the module doc.
  engine: Engram.Oban.SafeEngine,
  repo: Engram.Repo,
  # Staging poll cadence (default 1s). Fresh inserts dispatch instantly via the
  # notifier (pg_notify through the shared DB; Oban.Notifiers.PG when clustered,
  # see config/runtime.exs), so this poll only paces promotion of
  # scheduled/retry jobs and acts as a missed-notify safety net. A debounced
  # embed is a `scheduled` job, so every tick of this interval adds 0..tick to
  # its wait: 5s added up to 5s to every embed. 1s is Oban's default; the
  # source-less BEGIN/SELECT/COMMIT staging churn runs on the leader only (web
  # runs no plugins) and returns to about 5x its 5s rate: once a second, on one
  # node. Not measured on prod; re-check pg_stat_statements if it matters.
  stage_interval: :timer.seconds(1),
  # How long Oban waits for executing jobs to finish after SIGTERM before it
  # stops the producers out from under them. Oban's default is 15s, which was
  # survivable when every node ran queues and a replacement was rare. With the
  # dedicated worker service (ENGRAM_NODE_ROLE=worker) every deploy replaces
  # the ONE node executing jobs, so the default runs on every release.
  #
  # An embed job spends most of its life blocked on the Voyage API and routinely
  # exceeds 15s. Cut short, it stays `executing` in the DB with a dead owner and
  # nothing retries it until Oban.Plugins.Lifeline's rescue_after fires — 60
  # minutes by default. That is an hour of a note having no embedding, and it
  # looks exactly like "the queue is not draining".
  #
  # 45s, not more: the ECS container stopTimeout is 90s and the ALB
  # deregistration_delay is 60s (engram-infra main/envs/prod/{ecs,alb}.tf).
  # Oban's grace and the endpoint drain are siblings in the supervision tree,
  # so assume they can serialize — 45 keeps the worst case under the 90s
  # SIGKILL with room for BEAM teardown. On a web node this costs nothing:
  # queues: false means there is nothing executing to wait for.
  shutdown_grace_period: :timer.seconds(45),
  queues: [
    # The 2026-07-03 OOM crash-loop was NOT caused by embed concurrency — it was
    # the Lingua language-detector loading ~945 MB of full-accuracy n-gram models
    # off-heap during indexing (fixed via `low_accuracy_mode: true` → ~55 MB; see
    # lib/engram/keyword_index/lang_detect.ex + docs/context/lingua-language-detection-memory.md).
    # With that bounded, embed concurrency is back to 5 (peak ≈ 560 MB, safe under
    # the then 1024 MB task; now `memory_mib` in engram-infra
    # main/envs/prod/ecs.tf). ObanQueueConfigTest keeps a sane ceiling as a tripwire.
    # 10 since 2026-12-18: prod 7d showed embed queue wait p50 3.3 s and p95 at
    # or past the 20 s top bucket with NO Voyage throttling (15 retries in
    # 40,753 calls, zero 429s), so bursts overflowed 5 slots, not the upstream.
    # An embed job holds no DB connection across its Voyage call (EmbedNote
    # keeps that call outside any transaction).
    embed: 10,
    # A note whose embed killed the node once re-runs here ALONE, so a second
    # death is its own and not a neighbour's (EmbedNote.CrashGuard).
    embed_isolated: 1,
    # Version rebuilds (RebuildStaleNote, the v5 pass among them): never
    # ahead of a user's edit on `embed`, and 2 at a time at most, behind the
    # maintenance token bucket and the Qdrant optimizer gate (Engram.Rebuild).
    # Also the v5 dry run (RebuildDryRun, local planning only) and the paced
    # dense-vector jobs (FillDense4, CheckDense4, PurgeEmptyPoints).
    rebuild: 2,
    # Cron backstops. Three event workers still run here until the next
    # release moves them to :events (ObanQueueConfigTest @moving_to_events).
    maintenance: 2,
    # Small follow-ups a user's action triggers (vault-deleted email, Paddle
    # cancel, index-cap sweep): never behind a long backstop. Ships empty one
    # release ahead of its workers, so a rollback strands nothing
    # (ObanQueueConfigTest @moving_to_events).
    events: 2,
    # Key rotation (DEK, master key, provider migration) plus the bounded
    # envelope re-encode (ReencodeEnvelopes, priority 3, ~30 s per job). The
    # limit is PER NODE (Oban OSS), so this is not mutual exclusion: the
    # re-encode's safety against a rotation is its per-batch RotationGate
    # check and CAS write, not this queue.
    crypto_backfill: 1,
    # The 5-minute CIMD JWKS sweep (Engram.Workers.CimdJwksRefresh), off
    # `maintenance` so its vendor fetches never hold a backstop's slot. Ships
    # with the worker itself, so a rollback strands nothing that existed before.
    cimd_refresh: 1,
    # Hourly representation backfills (BackfillCrdtState, BackfillCrdtHead,
    # BackfillLinkKeys), off crypto_backfill so they never hold a rotation's slot.
    crdt_backfill: 1,
    export: 1,
    cleanup: 1,
    indexing: 2,
    # Link rewrites after a rename (Engram.Workers.RewriteNoteLinks), off
    # `indexing`: a 1k-note folder move on staging held indexing for minutes
    # (another tenant's extraction waited 407 s). One slot per node bounds
    # the WAL a rewrite storm writes at once (#2523 S5).
    link_rewrite: 1,
    # Overflow lane for CRDT unbind checkpoints under a reconnect storm (see
    # Engram.Notes.CheckpointGate + Engram.Workers.CheckpointNote).
    #
    # 3 is the UNSPLIT default and this file is where the unsplit default lives.
    # A node with no ENGRAM_NODE_ROLE runs the inline gate (CheckpointGate, 3)
    # AND this lane, both against one pool, so the pair costs 6 connections
    # there. That is the number POOL_SIZE 15 was budgeted around.
    #
    # The dedicated worker raises this to 6 in config/runtime.exs, under the
    # ENGRAM_NODE_ROLE=worker arm — NOT here. It can afford to: it never binds
    # a room so it never runs the inline gate, and its pool is 20. Raising it
    # here instead would put 6 + 3 = 9 on every unsplit node's pool of 15,
    # which with embed at 5 is the 2026-07-09 exhaustion shape. ObanQueueConfigTest
    # holds the 1..3 ceiling on this value as a tripwire.
    #
    # Why the worker gets 6 and not 3: cluster-wide overflow capacity used to be
    # 2 web nodes x 3 = 6 concurrent jobs. Consolidating the lane onto one
    # worker at 3 would have quietly halved it, doubling drain time for exactly
    # the reconnect storm this lane exists to absorb.
    #
    # These are ABSOLUTE limits — do NOT scale them with POOL_SIZE. They are
    # the backpressure that bounds a fan-out storm (2026-07-09), and raising
    # them in step with the pool would restore exactly the unbounded
    # concurrency they exist to prevent.
    #
    # They are a FLOOR on the pool, not a fraction of it: 6 reserved
    # connections only leaves usable headroom for REST/search/embed and
    # ungated room binds while POOL_SIZE stays comfortably above 6. Anything
    # near 6 starves everything else the moment a reconnect storm claims the
    # checkpoint budget.
    #
    # Deliberately does NOT restate prod's POOL_SIZE. That value lives in
    # engram-infra (main/envs/prod/ecs.tf) and nothing there points back here,
    # so a copy in this repo would silently go stale — the same cross-file rot
    # that made the original 10 a leftover rather than a decision.
    crdt_checkpoint: 3,
    # Direct-to-S3 attachment read-backs (Engram.Workers.VerifyAttachment).
    # Per node. Each job holds at most 8 concurrent 8 MiB segment reads
    # (about 64 MiB), so 4 is about 256 MiB of the 2 GiB worker task, and a
    # large file cannot stall small ones. ObanQueueConfigTest pins it.
    attachment_verify: 4,
    # Format-3 read-backs (spec 2026-12-16 section 6), their own lane so v3
    # inflate never delays a v2 verify. Per node, about 48 MiB a job. The
    # default; ATTACHMENT_VERIFY_V3_LIMIT in config/runtime.exs overrides it
    # (a task-definition change, no release). ObanQueueConfigTest pins it.
    attachment_verify_v3: 1,
    # ChatGPT file imports (Engram.Workers.ImportRemoteAttachments, spec
    # 2026-12-18 section 7.2). Per node, worker role only (a web node runs
    # no queues). Pulls are network bound and stay off the v3 lane so they
    # never starve seals; each job holds at most an 11 MB buffer or one
    # 8 MiB part. ObanQueueConfigTest pins it.
    attachment_import: 2,
    # Seals of small staged (MCP) uploads, read back in the same job
    # (Engram.Workers.SealAttachment). Per node; no file over 11 MB enters, so
    # an agent's small write never waits for a large one on
    # attachment_verify_v3. About 40 MiB a job. ObanQueueConfigTest pins it.
    attachment_seal_small: 2,
    # Decrypted copies for MCP downloads (Engram.Workers.CopyAttachment, spec
    # 2026-12-24). Per node, worker role only. An agent is waiting, so never
    # behind a v3 seal. Each job holds one 8 MiB segment sealed and open plus
    # one part (about 32 MiB; a format 1 file at most 32 MiB twice).
    # ObanQueueConfigTest pins it.
    attachment_copy: 2
  ],
  plugins: [
    # The oban_jobs Pruner (retention) and Reindexer are added at boot by
    # `Engram.Jobs.oban_config/1` (lib/engram/application.ex): their values
    # live in `Engram.Jobs`, the one home of job options.
    Oban.Plugins.Lifeline,
    {
      Oban.Plugins.Cron,
      # Backstops and time-based work. Work with a trigger (an edit, a version
      # bump, a plan change) is queued when it happens; these catch what that
      # missed. No two entries share a minute (ObanCronTest): they share the
      # 2-slot maintenance queue and one database.
      #
      # The daily heavy work shares ONE off-peak window, 10:00-11:15 UTC (04:00-05:15
      # MDT): after the 00-03 UTC bulk-import hours and clear of the 04:xx cluster that
      # swapped the database (Job Load Audit 2026-11-03). Dailies sit on free
      # minutes of the hour (no hourly entry fires there). PaddleReconcile 02:00
      # keeps its alert cadence; the tiny 05:15 / 05:40 jobs stay.
      # Minutes: reconcile :02 (every 3 h, plus the 10:02 re-verify), the
      # stalled-checkout scan every :x4/:x9, hourly jobs sit on :x3/:x8 or
      # :10/:25/:55 (data-migrations runner :33, legal notices :18,
      # attachment blob GC :03, CRDT head re-warm :48),
      # dailies on :00/:15/:30/:40/:45.
      crontab: [
        # A backstop (R6): writes queue their own jobs in their transaction,
        # and kick/0 queues a sweep the moment notes are marked. While a
        # version rollout is open the sweep chains itself every 5 min.
        {"2 */3 * * *", Engram.Workers.ReconcileEmbeddings},
        # The daily index-version re-verify; chains in 5-min hops while work
        # remains (ReconcileEmbeddings `@reverify_hops`).
        # It takes over a queued plain sweep (one sweep queued at a time).
        {"2 10 * * *", Engram.Workers.ReconcileEmbeddings,
         args: %{"mode" => "reverify"},
         replace: [scheduled: [:args], available: [:args], retryable: [:args]]},
        # Expired device-flow and OAuth codes/tokens. Cheap DELETEs. Hourly:
        # lookups already refuse expired rows and the cutoffs are 1 h / 7 d, so
        # this only bounds table size. Moved off :x4 for the 5-min scan (#2203).
        {"55 * * * *", Engram.Workers.CleanupDeviceAuthWorker},
        # Whole-population CRDT doc bloat gauges (#1706): one aggregate query.
        # Hourly because `last_value` gauges only exist on the node that ran
        # the job, so a deploy leaves every panel empty until the next run.
        # See the staleness contract in `Engram.PromEx.Crdt`.
        {"10 * * * *", Engram.Workers.CrdtBloatSweep},
        # An expired override keeps granting its limit until swept: hourly.
        {"13 * * * *", Engram.Billing.Workers.OverrideExpirySweep},
        # Retention prunes (client_logs Engram#792, idempotency keys #862,
        # census pings): hourly, so each run deletes an hour's worth.
        {"23 * * * *", Engram.Workers.ClientLogsPruner},
        {"28 * * * *", Engram.Workers.InstallPingsPruner},
        # analytics_events: two-year retention.
        {"58 * * * *", Engram.Workers.AnalyticsEventsPrune},
        # analytics_events monthly partitions, created ahead of time (no-op
        # while the table is unpartitioned).
        {"40 9 * * *", Engram.Workers.AnalyticsPartitions},
        # Backstop for TrashPurgeOwner, the per-owner job a delete schedules
        # for its expiry: starts one for any owner with trash past due.
        {"22 10 * * *", Engram.Workers.TrashPurge},
        # Self-healing data migrations (#1872): one pass of each one whose
        # ledger row is not done; a pass that finds no work closes it.
        # Also at boot, so an upgrade heals without waiting up to an hour. A boot
        # within the hour of a run is deduped by the worker's `unique` (intended).
        {"@reboot", Engram.Workers.DataMigrationsRunner},
        {"33 * * * *", Engram.Workers.DataMigrationsRunner},
        # Drift in app-kept bookkeeping (envelope format, link keys, payload
        # stamps, folder refs) found through partial indexes, not a nightly walk.
        # Free minutes only (no other entry fires there).
        {"12,27,42,57 * * * *", Engram.Workers.BookkeepingDrain},
        # Random-sample tripwire for the trigger-kept bookkeeping (NoteSplit and
        # NoteIndexState no longer re-verify daily, #2403). Read-only.
        {"17 * * * *", Engram.Workers.BookkeepingCanary},
        # Legal-change emails (notice + reminder): hourly so a deploy that
        # publishes a version announces it within the hour.
        {"18 * * * *", Engram.Workers.LegalNoticeDispatch},
        # The one-off full body audit: starts within the hour of the
        # `body_drift_audit` flag going on, a no-op while it is off or done.
        # Not in hour 10: the daily oban_jobs reindex has 10:37.
        {"37 0-9,11-23 * * *", Engram.Workers.BodyDriftAuditRun},
        # The one-off drop of the stored keyword vectors (no undo): a no-op
        # without both `keyword_vector_drop*` flags, and once done. Minute 0:
        # its 30 minute wait ends before the repair walk's minute 52. Dailies
        # hold 2:00, 10:00 and 11:00.
        {"0 0-1,3-9,12-23 * * *", Engram.Workers.DropKeywordVectors},
        # The move to 4-bit dense vectors: adds and fills the vector, then the
        # one-off drop of the 16-bit one (no undo). No-ops without their flags.
        # Hours left out hold a daily or weekly entry on the same minute.
        {"15 0-4,6-9,12-23 * * *", Engram.Workers.FillDense4},
        {"40 1-4,6-8,11-23 * * *", Engram.Workers.DropDenseVectors},
        # Counts, then deletes, the points that hold no vector. A no-op without
        # its flags. Not 10:22, the trash purge's.
        {"22 0-9,11-23 * * *", Engram.Workers.PurgeEmptyPoints},
        # The index rebuild's state line, a no-op unless `rebuild_report` is on.
        {"45 0-9,11-23 * * *", Engram.Workers.RebuildReport},
        # Copies old stored bodies into version history while the `body_keep`
        # flag says so. Not 10:30, the inactivity cleanup's. Every other hour: a
        # tick only starts a run, and the two walks share the minute.
        {"30 0-8/2,12-22/2 * * *", Engram.Workers.BodyKeepRun},
        # Empties old stored bodies the CRDT state gives back while the
        # `body_stamp_backfill` flag says so.
        {"30 1-23/2 * * *", Engram.Workers.BodyStampBackfillRun},
        # Deletes stored `node_modules`-like empty folders while the
        # `tool_folder_cleanup` flag says so. The hours ReconcileEmbeddings
        # leaves :02 free.
        {"2 1,4,5,7,8,11,13,14,16,17,19,20,22,23 * * *", Engram.Workers.ToolFolderCleanup},
        {"38 * * * *", Engram.Workers.IdempotencyPrune},
        # Vector cache expiry: rows 24 h after insert, hourly in capped batches.
        {"8 * * * *", Engram.Workers.VectorCachePrune},
        # Jobs held while the v5 rebuild is `on` (Rebuild.hold/1) run again
        # within the hour of it going off; a no-op while it is on (#2375). Also
        # the backstop for a key rotation whose standby job is gone (#3198).
        {"7 * * * *", Engram.Workers.ReleaseRebuildHeld},
        # Note-version outbox copies whose FinalizeRevision job was lost
        # between commit and enqueue (#1710).
        {"43 * * * *", Engram.Workers.FinalizeRevisionSweep},
        # Every CRDT persist NULLs crdt_head; this re-warms them (a continuing
        # self-heal, never done; see docs/context/data-migrations-ledger.md).
        {"48 * * * *", Engram.Workers.WarmCrdtHeads},
        # Daily: the same discovery, but a cursor walk per vault with a cold
        # candidate (heals a split no discovery path names by id).
        {"40 10 * * *", Engram.Workers.WarmCrdtHeads, args: %{"walk" => true}},
        {"5-59/15 * * * *", Engram.Workers.DrainStrandedTails},
        # Export archives past the 3-day download window (#859).
        {"53 * * * *", Engram.Workers.ExportExpirySweep},
        # Chunked-upload sessions idle for 24h.
        {"25 * * * *", Engram.Workers.AttachmentUploadExpiry},
        # Blobs of attachments soft-deleted over 24h ago (#2159): a soft
        # delete never touches storage, this reaps the bytes later.
        {"3 * * * *", Engram.Workers.AttachmentBlobGC},
        # Pending attachment verifies (#2896): the oldest-pending alert and
        # the stuck-row re-enqueue. Each run chains the next 5 min out; this
        # hourly entry restarts a lost chain.
        {"32 * * * *", Engram.Workers.VerifyAttachmentSweep},
        # keyword_feed trim (security F2): a no-op unless the Tantivy keyword
        # store is configured; there each run chains the next 5 min out and
        # this hourly entry restarts a lost chain.
        {"47 * * * *", Engram.Workers.TrimKeywordFeed},
        # kwsearch bulk load, reload and drift repair (roadmap P2 tasks 3
        # and 5): a no-op unless the feed is written; chains while a walk is
        # open, this hourly entry restarts a lost chain.
        {"52 * * * *", Engram.Workers.ReconcileKeywordIndex},
        # Paddle drift check. Daily: drift logs at :error to Sentry, and a
        # repair is manual, so more runs would only repeat the alert.
        {"0 2 * * *", Engram.Billing.Workers.PaddleReconcile},
        # Stalled-checkout scan: Paddle sends no webhook for a payment parked at
        # action_required (3DS / Apple Pay approval), so poll for it (#1157).
        # Every 5 min on :x4/:x9 (device-auth cleanup and upload expiry moved
        # off it). The interval must equal Reconciliation's
        # @stalled_scan_window_seconds; windows are anchored on the tick itself
        # (PaddleReconcile.scan_anchor/1), so they tile the hour (#2203).
        {"4-59/5 * * * *", Engram.Billing.Workers.PaddleReconcile,
         args: %{"scan" => "stalled_checkouts"}},
        {"30 10 * * *", Engram.Workers.InactivityCleanup},
        # Fair-use over 3 consecutive DAYS: a daily question.
        {"0 10 * * *", Engram.Workers.OriginAbuseSweep},
        # Live attachment rows whose blob sits behind a delete marker: one
        # job per vault, restores from bucket versions (#2159). Also queued
        # on the read that finds a blob missing.
        {"45 10 * * *", Engram.Workers.ReconcileAttachmentBlobs},
        # Bloated CRDT docs rebuilt as a new lineage generation (25 per run),
        # and expired lineage archives purged. Compaction is a no-op until
        # the `crdt_compaction` flag is on (the plugin floor speaks `gen`).
        {"15 10 * * *", Engram.Workers.CrdtCompact},
        # Cross-store reconciliation (#1576): a note whose points are gone is
        # unsearchable until this finds it. Daily because a pass is
        # O(collection); revisit around 1M points with a resumable cursor.
        {"0 11 * * *", Engram.Workers.OrphanSweep},
        # Daily self-host install census; no-op on SaaS and unless opted in.
        {"15 5 * * *", Engram.Workers.TelemetryHeartbeat},
        # CIMD document refresh (#1642): documents carry a 24 h TTL.
        {"40 5 * * *", Engram.Workers.CimdRefresh},
        # CIMD JWKS refresh (#1974): keeps the persisted key set fresh so the
        # token path never fetches. Schedules the sweep 1-30 s out.
        {"1-59/5 * * * *", Engram.Workers.CimdJwksSchedule},
        # Yesterday's account and vault snapshots for the operator insights. Near
        # midnight on purpose: the row is "the state as of the run" under
        # yesterday's date. Incremental (narrow sizes, unchanged vaults copied).
        {"40 0 * * *", Engram.Workers.DailySnapshot},
        # Account facts onto PostHog persons; no-op unless PostHog is configured.
        # :15, not :25 (upload expiry's hourly minute).
        {"15 11 * * *", Engram.Workers.PostHogPersonSync}
      ]
    }
  ]

# Configure Elixir's Logger.
#
# Crash reports render `Exception.format/3` of the crash reason, and
# MatchError/KeyError/... messages inspect the term that blew up (a channel's
# client payload, a note). SafeTranslator runs first, sanitizes the reason via
# Engram.Logger.SafeException, and hands the report to Logger.Translator.
config :logger,
  translators: [
    {Engram.Logger.SafeTranslator, :translate},
    {Logger.Translator, :translate}
  ]

# `metadata:` declares which keys are emitted in formatter output. Credo's
# `Warning.MissedMetadataKeyInLoggerConfig` check fails for any structured
# metadata key passed to Logger.* without being listed here. New metadata
# keys must be added to this list (and any per-env override in
# config/runtime.exs / config/prod.exs).
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [
    :adjustment_id,
    :attachment_id,
    :attachment_ids,
    :app_version,
    :at_risk,
    :attempt,
    :aud_form,
    :backfill,
    :base_hash,
    :body_bytes,
    # Facts of `Engram.Workers.BodyRepairRun`.
    :board_text,
    :edited_after,
    :outcome,
    :outcomes,
    :replacement_only,
    :restorable,
    :saved_on,
    :seen,
    :side,
    :body_kind,
    :body_size,
    :browser,
    :canvas_blank_with_body,
    :canvas_board_beside_keys,
    :canvas_board_only_in_body,
    :canvas_cards_only_in_body,
    :canvas_shown_empty,
    # The counts of `Engram.Workers.BodyKeepRun`.
    :already_saved,
    :equal,
    :gone,
    :met,
    :mode,
    :not_saved,
    :not_saved_why,
    :saved,
    :why,
    :would_save,
    # And of `Engram.Workers.BodyStampBackfillRun`.
    :already_stamped,
    :failed,
    :failed_why,
    :kept,
    :kinds,
    :no_body,
    :stamped,
    :would_stamp,
    :op_id,
    :cap,
    :category,
    :chain_broken,
    :changed_body,
    :changed_state,
    # Emitted by every OAuth/MCP refusal via Engram.OAuth.log_refusal/3. Credo's
    # MissedMetadataKeyInLoggerConfig never flagged it because the key is built
    # inside Metadata.with_category/3, where the static check cannot see it — so
    # the field the mcp-connector-refused alert facets on was invisible in dev
    # and test output. Prod was unaffected (all_except, see config/prod.exs).
    :cimd_host,
    :classes,
    :counted_under_pressure,
    :clerk_user_id,
    # Reuse kills (Engram.OAuth, #2299), with :successor and :used_seconds_ago.
    :client_agent,
    :client_id,
    :client_next,
    :client_version,
    :column,
    :compared,
    :conn_id,
    :constraint,
    :content_type,
    :created,
    :customer_id,
    :declared_bytes,
    :derived,
    :device_empty,
    :device_id,
    :dialed_ip,
    :drift,
    :drift_kind,
    :drift_reason,
    :drift_reasons,
    :duration_ms,
    :edges_body,
    :edges_state,
    :effective_type,
    :elapsed_ms,
    :elapsed_ms_min,
    :empty,
    :error_class,
    :error_code,
    :error_kind,
    :error_message,
    :error_name,
    :error_reasons,
    :event_id,
    :event_type,
    :exception,
    :exception_struct,
    :failed_count,
    :family,
    :family_id,
    :field,
    :fields,
    # The ChatGPT file import's argument shape (`RemoteImport.record_shape/1`): field
    # names and hosts only, never a URL or a value.
    :file_params_hosts,
    :file_params_shape,
    :first_reason,
    :from_table,
    :grant_type,
    :hash_of,
    :held,
    :ip_matched,
    :job_id,
    :kept_count,
    :key_count,
    :keys_only,
    :kind,
    :last_id,
    :last_id_hmac,
    :left,
    :leftover_any_notes,
    :leftover_any_properties,
    :leftover_any_users,
    :leftover_any_vaults,
    :leftover_other_notes,
    :leftover_other_properties,
    :leftover_other_users,
    :leftover_other_vaults,
    :leftover_raw_text_notes,
    :leftover_raw_text_properties,
    :leftover_raw_text_users,
    :leftover_raw_text_vaults,
    :leftover_reserved_name_notes,
    :leftover_reserved_name_properties,
    :leftover_reserved_name_users,
    :leftover_reserved_name_vaults,
    :leftover_unreadable,
    :live,
    :loki_ship,
    :matched,
    :max_attempts,
    :message,
    :method,
    :mismatched,
    :module,
    :mtls_clientcert_subject,
    :new_dek_version,
    :node,
    :nodes_body,
    :nodes_state,
    :normalized_email_hash,
    :not_derivable,
    :not_projectable,
    :note_id,
    :note_ids,
    :note_hmac,
    :null_state,
    :only_in_body,
    :only_in_state,
    :os,
    :owner_user_id,
    :paddle_price_id,
    :paddle_secret_index,
    :paddle_subscription_id,
    :payload_keys,
    :payment_method,
    :payment_status,
    :phase,
    :plan,
    :platform,
    :plugin_version,
    # Engram.PluginRefusals: the floor that refused, and whether the email is on.
    :min_version,
    :sending,
    :prefix,
    :price_id,
    :properties_only_in_body,
    :properties_unshown,
    :properties_unreadable,
    :property_and_text_differ,
    :property_only_in_body,
    :qdrant_id,
    :queue,
    :read_source,
    :reason,
    :reason_label,
    :rejected_type,
    # Engram.Logs re-emit: identical client lines in one batch, written once.
    :repeat,
    :replacement,
    :request_id,
    :request_path,
    :request_query,
    :result,
    :retry_reason,
    :rivals,
    :route,
    :row_id,
    :run_id,
    :scanned,
    :seconds_since_revoked,
    :served_hash,
    :started_at,
    :size_bucket,
    :server_version,
    :ship,
    :span_id,
    :state_bytes,
    :status,
    :step,
    :storage_key,
    :store,
    :stored_hash,
    :successor,
    :surface,
    :suspects,
    :table,
    :tail_matched,
    :tail_mismatched,
    :tail_only,
    :tail_unexplained,
    :tool,
    :topic,
    :total_count,
    :trace_id,
    :transaction_id,
    :trashed_at_risk,
    :trashed_canvas_blank_with_body,
    :trashed_canvas_board_beside_keys,
    :trashed_canvas_board_only_in_body,
    :trashed_canvas_cards_only_in_body,
    :trashed_canvas_shown_empty,
    :trashed_drift_reasons,
    :trashed_null_state,
    :trashed_properties_only_in_body,
    :trashed_properties_unreadable,
    :trashed_properties_unshown,
    :trashed_property_and_text_differ,
    :trashed_property_only_in_body,
    :trashed_scanned,
    :trashed_total,
    :trashed_unexplained,
    :trigger,
    :unexplained,
    :unmet,
    :unreadable,
    :upstream,
    :used_seconds_ago,
    :user_agent,
    :user_id,
    # Hashed account id (`Engram.Crypto.HMAC.hash_user_id/1`), e.g. egress_heavy_account.
    :user_id_hmac,
    :vault_id,
    :vaults_left,
    :visibility,
    :walk_fixed,
    :walk_left,
    :went_offline,
    :windows,
    :within_grace,
    :worker,
    :written
  ]

# JSON has one owner, `Engram.Json` (Rust). Phoenix: every `json/2` reply and
# socket message. Postgrex: `json` and `jsonb` columns.
config :phoenix, :json_library, Engram.Json
config :postgrex, :json_library, Engram.Json
config :ex_aws, :json_codec, Engram.Json

# Reply bodies of every HTTP client in the app; request bodies are encoded at
# the call (`Engram.Json.fragment/1`), as Req has no option for its encoder.
config :req, default_options: [decoders: [json: Engram.Json, json_api: Engram.Json]]

# Audio formats Obsidian recorders produce that the `mime` library does not
# name. Without these, Storage.MimeWhitelist.detect_mime/1 calls them
# application/octet-stream and the upload is refused. Compile-time, but Mix
# recompiles `mime` on its own when this map changes. Only add what the
# library lacks: an extension it already maps (e.g. .opus) fails its build.
config :mime, :types, %{
  "audio/mp4" => ["m4a"],
  "audio/ogg" => ["ogg"],
  "audio/flac" => ["flac"]
}

# Phoenix logs socket connect params verbatim ("CONNECTED TO ... Parameters:
# %{...}") at :info, and its default filter is ["password"] only — so the raw
# WS auth token was printed on every connect, into CloudWatch and Loki.
#
# Filtered here rather than with `log: false` on the socket: this is the one
# place every param-logging path routes through (Plug.Logger, socket connect,
# any socket added later), so a new socket inherits the filter instead of
# needing to remember the flag.
#
# Matching is String.contains?/2 on the KEY (phoenix/logger.ex), not equality,
# so each entry is a substring: "token" covers access_token / refresh_token /
# next_refresh_token,
# and "code" covers device_code / user_code / code_verifier / code_challenge.
# The RFC 8628 device code redeems into both tokens, so it is a bearer
# credential in its own right for its 300s life — an earlier version of this
# list claimed "token" covered it, which was wrong.
config :phoenix, :filter_parameters, [
  "password",
  "token",
  "invite",
  "secret",
  "code",
  "authorization",
  # Direct-to-S3 attachments (#2896): a client-generated file key (start)
  # and the unkeyed plaintext digest (complete, a fingerprint of the file).
  "file_key",
  "plaintext_digest",
  # Attachments v3: per-segment sealed lengths (start) and the sealed index
  # (download targets), content fingerprints (spec 2026-12-16 section 7).
  "sealed_len",
  "segment_index",
  # The ChatGPT file import (spec 2026-12-18 section 8.4): a signed URL to
  # the user's file, a bearer secret for its lifetime.
  "download_url"
]

# Key provider defaults (overridden by runtime.exs via env vars)
config :engram,
  key_provider: Engram.Crypto.KeyProvider.Local,
  dek_cache_ttl_ms: 3_600_000

# T3.5.5 / M3 — boot canary verification. Default on; tests disable to
# avoid sandbox-checkout coupling at supervisor start.
config :engram, :boot_canary_enabled, true

# Rate limiter backend. Default :ets (per-node, no deps — self-host/dev/test).
# SaaS clustered prod flips to :distributed_ets in runtime.exs when
# DNS_CLUSTER_QUERY is set (cluster-shared via PubSub broadcast).
config :engram, EngramWeb.RateLimiter, backend: :ets

# Telemetry/log HMAC key for hashing user ids (Engram.Crypto.HMAC).
# Throwaway default for dev/test; prod overrides via runtime.exs from a
# high-entropy secret. NOT an encryption key — it obscures identifiers in metric
# labels and log lines, and in `Engram.Accounts.DeletedIdentities`' rows.
config :engram, :hmac_key_user_id, "dev-hmac-key-do-not-use-in-prod"

# Analytics-id HMAC key (Engram.Observability.PostHog.analytics_id/1).
# Separate from :hmac_key_user_id on purpose — domain separation is the whole
# point of a keyed hash, and sharing one key across two purposes throws it
# away. Throwaway default for dev/test; prod overrides via runtime.exs.
config :engram, :hmac_key_analytics_id, "dev-analytics-key-do-not-use-in-prod"

# Sentry before_send: drops client-side request failures, then scrubs PII
# (Engram.Sentry.EventFilter). Compile-time so it applies wherever Sentry captures,
# including the no-DSN dev/test case if a future test exercises a Sentry stub.
# DSN, release tag, environment_name, and source-context flags live in
# runtime.exs (gated on SENTRY_DSN).
config :sentry,
  context_lines: 5,
  before_send: {Engram.Sentry.EventFilter, :before_send},
  client: Engram.Observability.SentryFinchClient

# OpenTelemetry tracing is off by default. runtime.exs flips the
# exporter to :otlp only when OTEL_EXPORTER_OTLP_ENDPOINT is set.
config :opentelemetry, traces_exporter: :none

# Drop span EVENTS. The only producer is `record_exception/3` (Bandit and
# Phoenix, on a crashing request), whose `exception.message` inspects the
# failing term and `exception.stacktrace` prints top-frame arguments: note
# paths, payloads, Paddle customer data. Events are added after span start, so
# SpanScrubber cannot reach them. Triage keeps `error.type` + status + route.
# If app code ever calls `Tracer.add_event`, raise this and scrub instead.
config :opentelemetry, event_count_limit: 0

# Make the W3C trace-context propagator explicit. Inbound `traceparent`
# headers (from the plugin and web SPA) parent the server span onto the
# client span. Previously inherited from the SDK default, declared here so
# leg-A continuation cannot silently break.
config :opentelemetry,
  text_map_propagators: [:trace_context, :baggage]

# Full-jitter window (ms) advertised to clients in the sync-channel join reply.
# On reconnect after a drop (e.g. a graceful node drain), clients wait
# random(0, this) before reconnecting so a drained fleet doesn't stampede the
# freshly-booted node. Client-side default + clamp guard a missing/bad value.
#
# No env var: the RECONNECT_JITTER_MAX_MS override was never set in any deploy
# and was dropped. SyncChannel reads this at call time, so an incident can
# still widen the window per-node via `Application.put_env/3` from a remote
# console; re-add the env read if it ever needs to be fleet-wide.
config :engram, :reconnect_jitter_max_ms, 5_000

# Retention for the client_logs plugin remote-log sink. Rows older than this
# are deleted hourly by Engram.Workers.ClientLogsPruner (Engram#792). 7 days
# covers "a user reports a bug, we look"; warn/error lines also live in Loki
# and CloudWatch for ~30 days.
config :engram, :client_logs_retention_days, 7

# false = client_logs stores only warn/error and the info allowlist in
# Engram.Logs.PersistPolicy (SaaS). runtime.exs sets true for CI and self-host
# (Engram.RuntimeConfig.client_logs_persist_all?/2); test.exs sets true.
config :engram, :client_logs_persist_all, false

# Per-user budget for single-folder creates (POST /api/folders, #2161). Each
# create is a pooled tenant transaction that can take the vault change_seq row
# lock, so an unbounded client drains the Ecto pool for every tenant. Normal
# traffic is a few per hour; the plugin's first-sync seeding posts one per
# empty folder in sequence, hence the headroom. Bulk callers use /folders/batch.
# Spent by Engram.Folders.create_markers/3, one unit per call (REST single,
# REST batch, MCP create_folder). Keyed per USER, not per vault: first-syncing
# two vaults at once shares the one budget.
config :engram, :folder_create_rate_limit, limit: 120, period_ms: 60_000

# Folder-create calls in flight at once (Engram.Folders.CreateGate, #2161),
# PER NODE. Creates of one vault serialize on its change_seq row, so more in
# flight only hold more connections; `limit` is half a web node's pool of 10.
# A caller waits up to `acquire_timeout` ms, then gets the budget's 429.
config :engram, :folder_create_gate,
  limit: 5,
  per_user: 2,
  acquire_timeout: 2_500,
  max_waiting: 64,
  max_waiting_per_user: 32,
  retry_after_ms: 1_000

# Whole-vault tree builds at once (Engram.Notes.TreeGate), PER NODE. CPU and
# heap bound, so few; past `acquire_timeout` ms a caller builds anyway.
config :engram, :vault_tree_gate,
  limit: 4,
  per_vault: 1,
  acquire_timeout: 10_000,
  max_waiting: 64

# The paged tree reads (Engram.VaultTree.Gate), PER NODE and keyed by vault.
# One page is short, so a waiter past `acquire_timeout` ms means a busy node:
# it gets a 429 and comes back.
config :engram, :vault_tree_walk_gate,
  limit: 3,
  per_user: 1,
  acquire_timeout: 2_500,
  max_waiting: 64,
  max_waiting_per_user: 8,
  retry_after_ms: 1_000

config :engram, :vault_tree_children_gate,
  limit: 3,
  per_user: 2,
  acquire_timeout: 2_500,
  max_waiting: 64,
  max_waiting_per_user: 16,
  retry_after_ms: 1_000

# GET /api/billing/checkout-transactions/:id makes one live Paddle call per
# request, against the API quota the webhook follow-ups and reconciliation
# share. The SPA calls it once per "Try again". Keyed per user.
config :engram, :checkout_transaction_rate_limit, limit: 10, period_ms: 60_000

# GET /api/billing/paddle-client?transaction_id= makes one live Paddle call for
# anyone, logged out. One budget for the whole app, on top of the per-IP limit:
# Paddle allows 240 requests a minute per address and then refuses that address
# for 60 s, refund cancels and plan changes included. The window is fixed, so
# up to twice the limit can pass around its edge: 120, half of Paddle's.
config :engram, :payment_link_rate_limit, limit: 60, period_ms: 60_000

# Attempts to test a device user code, per signed-in user
# (EngramWeb.Plugs.UserCodeRateLimit). A person typing a code makes a handful.
config :engram, :user_code_rate_limit, limit: 20, period_ms: 60_000

# ex_aws HTTP client: Req (first-party in ex_aws 2.7). Req uses its own default
# Finch pool, so the backend carries no hackney dependency. :req_opts sets the
# per-request timeout, mirroring the old adapter's 30s recv_timeout. Req handles
# body-less (HEAD) responses natively, so no shim is needed for HEAD requests.
config :ex_aws, :http_client, Engram.Aws.ReqClient
config :ex_aws, :req_opts, receive_timeout: 30_000

# A presigned URL stops working when the credentials that signed it expire.
# With static keys that never happens; with ECS task-role credentials ex_aws
# keeps signing with its cached set until this long before it expires
# (default 5 min). 15 min outlives the 10 min direct-attachment URLs
# (Engram.Attachments.Direct.url_ttl_seconds/0) with 5 min to spare; the
# test in test/engram/aws/credentials_test.exs holds that. Compile-time in
# ex_aws (Application.compile_env), so it must live here, not runtime.exs.
config :ex_aws, :auth_refresh_lead_time, 15 * 60 * 1000

# joken_jwks drives its Tesla client with Erlang's built-in httpc adapter, so
# the JWKS verification path needs no hackney. dev.exs and test.exs set this
# too; pinning it in base config keeps prod off Tesla's default adapter.
config :tesla, JokenJwks.HttpFetcher, adapter: Tesla.Adapter.Httpc

# MCP section/outline parsing (Engram.MCP.ParseGate): at most `limit` comrak
# parses in flight per node (unset: dirty CPU schedulers - 1, min 1; set
# `limit: n` to override). A caller waits up to `acquire_timeout` ms for a
# slot (at most `max_waiting` queue) and `parse_timeout` ms for the result,
# all within one `deadline_ms` per tool call, then gets a fixable error; the
# parse itself still finishes.
config :engram, Engram.MCP.ParseGate,
  acquire_timeout: 5_000,
  parse_timeout: 15_000,
  max_waiting: 16,
  deadline_ms: 20_000

# Search concurrency (Engram.Search.Gate), PER NODE: at most `per_user`
# Qdrant search requests in flight per user and `limit` in total, sized to
# Qdrant's ~4 search threads. Per node, so the cluster allows nodes x these:
# prod's 2 web nodes let one user reach 4 in flight, and all users 8 against
# Qdrant's 4 threads (plus the worker's). A caller waits up to `acquire_timeout` ms for a slot (at
# most `max_waiting` queued, `max_waiting_per_user` per user), then gets a
# busy error (MCP `rate_limited`, REST 429 with retry-after).
#
# `admission_*` bound WHOLE searches (query embed + every Qdrant request,
# `Engram.Search.Gate.admit/2`), same wait and busy error. Total kept under
# Req's default Finch pool (50 per host), so one node's searches cannot drain
# it; one user gets `admission_per_user` running and that many queued.
config :engram, :search_gate,
  limit: 4,
  per_user: 2,
  acquire_timeout: 2_500,
  max_waiting: 32,
  max_waiting_per_user: 8,
  admission_limit: 32,
  admission_per_user: 4,
  admission_max_waiting: 64,
  admission_max_waiting_per_user: 4

# Self-host install census ping: prod builds only, so a dev `mix phx.server` or a
# source run never pings the real collector and pollutes the install count.
config :engram, :census_ping, config_env() == :prod

# Note version history (#1710). On in dev and test. Prod reads
# HISTORY_RECORDING in runtime.exs and stays OFF until #1713 (DEK rotation
# covers note_revisions) and #1715 (the orphan sweep walks revisions/) ship:
# before #1713 a key rotation would make stored versions undecryptable, and
# before #1715 a deleted account's blobs would stay in storage.
config :engram, :history_recording, true
config :engram, :history_session_gap_minutes, 10

# Legal-notice emails per second, fleet-wide (`LegalNoticeEmail.paced/1`).
# Resend's API limit is per team and shared with every other email we send
# (resend.com/docs/api-reference/rate-limit; the default was 2/s), so the
# bulk notice takes half of the old default and leaves the rest for signup
# and billing mail. 2282 users take about 38 minutes. A 429 still snoozes.
config :engram, Engram.Workers.LegalNoticeEmail, sends_per_second: 1

# ENGRAM_SKIP_NIF=1 compiles the Elixir code without the Rust release build of
# Engram.Native, for tools that only read code (the ElixirLS language server
# on a small shared box). Engram.Native then has no NIF library: never run
# the app or tests in this mode. Unset (every normal build) changes nothing.
if System.get_env("ENGRAM_SKIP_NIF") == "1" do
  config :engram, Engram.Native, skip_compilation?: true
end

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
