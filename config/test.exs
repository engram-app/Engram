import Config

# Builds the NIF with its `test-hooks` NIFs (the fixed-nonce envelope seal,
# for byte parity with :crypto). Set in dev.exs AND test.exs, never prod.exs:
# Rustler writes one priv/native/engram_native.so that every MIX_ENV shares
# (_build/<env>/lib/engram/priv is a symlink to priv/), and a module whose
# NIF library exports a function it lacks fails to load. So dev and test must
# build the same exports; only the release build drops them.
config :engram, Engram.Native, features: ["test-hooks"]

# Raise rate-limit ceiling in tests so auth controller tests don't get 429.
# All test connections share 127.0.0.1 as remote_ip; a production-level limit
# of 10 req/min would be exhausted immediately across the full test suite.
# The RateLimitTest validates the 10-req limit explicitly, with per-test resets.
config :engram, :rate_limit_override, 10_000

# bcrypt's cheapest cost. At the default (12) one hash takes ~290 ms on CI, in
# the setup of every password test. Only here: bcrypt_test_cost_test.exs.
config :bcrypt_elixir, log_rounds: 4

# The S3 name reads run as in prod, where the `note_name` ledger is done
# (`Engram.Notes.Location.on?/0`). A test of the fallback puts a per-process
# `ServiceConfig.put_override(:name_reads_ledger, :read)`: the ledger row,
# which the test DB never completes.
config :engram, :name_reads_ledger, :done
# Names-only reads (`Engram.Notes.Location.names_only?/0`) also wait on the
# `note_name_key` ledger, done in prod once it has keyed every legacy note.
# Every row a test writes is keyed by the trigger, so the suite runs as
# done; a test of the gate puts `:note_name_key_ledger, :read`.
config :engram, :note_name_key_ledger, :done
# Folder listings read `folders.explicit` as in prod, where its ledgers are
# done (`Engram.Folders.Rows.explicit_reads?/0`). A test of the marker
# fallback puts a per-process override of `:explicit_folders_ledger`, `:read`.
config :engram, :explicit_folders_ledger, :done
# Prod's post-contract shape: the marker write stop is live (release D),
# `notes.path_*` writes are stopped and release P's drop has run. The test DB
# matches (`Engram.ProdShape`). A test of an older shape restores it and puts
# `put_override(:folder_marker_stop | :path_write_gate | :path_contracted,
# false)` per process.
config :engram, :folder_marker_stop, true
config :engram, :path_write_gate, true
config :engram, :path_contracted, true
# Holds the boot contracts so `engram.migrate` alone never drops anything;
# `engram.prod_shape` lifts it for its own run. A test that runs a drop puts
# `:assume` and restores `:hold`.
config :engram, :contract_floors, :hold
# The OAuth limiter's coarse per-IP bucket (EngramWeb.Plugs.OAuthRateLimit):
# every test shares 127.0.0.1, so it needs the same high ceiling.
config :engram, :oauth_ip_rate_limit_override, 10_000

# The CIMD jwks_uri address check resolves DNS; tests stub it so they never
# touch the network (Engram.Test.StubResolver).
config :engram, :cimd_jwks_resolver, {Engram.Test.StubResolver, :resolve}

# Backfill chains' pressure gate (Engram.Backfill.Throttle): a fixed reading,
# since a real one sees every other test's open sandbox transaction.
config :engram, :backfill_pressure_reader, Engram.Test.FakePressure

# Same rationale for the pre-auth (vault-pipeline) limiter: it now covers
# every vault path, so without a high ceiling the shared 127.0.0.1 test IP
# would accumulate across ConnCase tests and flake on 429. The dedicated
# PreAuthRateLimitTest sets its own low override per-test to exercise limits.
config :engram, :pre_auth_rate_limit_override, 10_000

# T3.5.5 / M3 — boot canary disabled in tests; supervisor start runs
# before sandbox checkout, and the canary table is per-sandbox. Tests
# cover BootCanary directly via Engram.Crypto.BootCanaryTest.
config :engram, :boot_canary_enabled, false

# No boot-time Oban insert under the SQL sandbox; tests drive the worker.
config :engram, :analytics_partitions_on_boot, false

# `Oban.Testing.perform_job/2` runs `perform/1` in the CALLING test process, so
# a `:low` demote inside a worker would strand the test process at `:low` for
# the rest of that test rather than dying with a job process. Keep background
# jobs at `:normal` under test; `Engram.Workers.BackgroundPriorityTest` covers
# the demote itself in an isolated process.
config :engram, :background_job_priority, :normal
config :engram, :origin_stats_flush_ms, nil
config :engram, :origin_stats_flush_on_terminate, false
# Folded analytics counts (Engram.Analytics.Folds): tests flush by hand.
config :engram, :analytics_folds_flush_ms, nil
config :engram, :analytics_folds_flush_on_terminate, false
# Client-log budget warnings (Engram.Logs.BudgetDrops): tests flush by hand.
config :engram, :client_log_budget_drops_flush_ms, nil

# CheckpointGate inline limit raised out of the way for tests: the gate is a
# process-global counter shared by the whole (partly async) suite, and many
# tests spin real CRDT rooms whose unbind checkpoints acquire it. A low limit
# would let one test's room fill the gate and make an UNRELATED room's unbind
# overflow to the manual test Oban (which never runs the job), so its edit would
# not materialize. Tests that exercise the overflow path set this to 0 locally.
config :engram, :checkpoint_inline_limit, 1000

# Pacing OFF by default in tests so fan-out delivery stays synchronous and
# existing broadcast/e2e timing assertions are unaffected. The pacer's own
# test flips it on per-test.
config :engram, :fanout_pacing_enabled, false

# #619 — bootstrap admin advisory lock disabled in tests. It's a global
# pg_advisory_xact_lock; under the SQL sandbox (one transaction per test) it's
# held for the whole test and deadlocks once enough user-creating tests run
# async. Role assignment stays correct via the row-based bootstrap_pending?
# check; the lock only guards true-concurrent first-signups, which can't happen
# across isolated sandbox transactions. Prod keeps it (defaults true).
config :engram, :admin_bootstrap_lock_enabled, false

# The guard queries pg_roles at boot. Under the SQL sandbox that checkout has
# no owner, so it would fail the whole application start. `enforced?/0` is
# covered directly by Engram.Repo.TenancyGuardTest, which can also drop the
# role — the interesting case a boot-time call could never reach.
config :engram, :tenancy_guard_enabled, false
# Compiles in `Engram.Notes.CanvasHeal`'s snapshot test seam (never in prod).
config :engram, :canvas_heal_test_seams, true
# No pause between the sweep's heals.
config :engram, :canvas_heal_pause_ms, 0
# No boot-time mint under the SQL sandbox; tests mint via SetupToken.mint/1.
config :engram, :setup_token_on_boot, false

# Configure your database. The connection (DATABASE_URL, MIX_TEST_PARTITION)
# and pool_size are env-derived, so they live in config/runtime.exs; see the
# comment there for why they must stay out of this file.
config :engram,
       Engram.Repo,
       pool: Ecto.Adapters.SQL.Sandbox,
       # ExUnit's own timeout (test_helper.exs, or a test's tag) ends a hung
       # test. The default 120 s here would take the connection away first.
       ownership_timeout: :infinity,
       # A DIFFERENT mechanism from pool_size (config/runtime.exs), and the pool_size
       # knob cannot help it: processes a test spawns do not take their own
       # connection, they share the OWNER's single checked-out one. So a batch
       # that fans out to N processes (any Task.async_stream over per-entry
       # transactions) serializes all N through one connection, and
       # queueing there is the designed behaviour rather than a shortage.
       #
       # DBConnection's defaults (queue_target 50ms / queue_interval 1000ms)
       # are a PRODUCTION backpressure heuristic: once waits exceed the target
       # it shirks requests instead of queueing them, so an overloaded pool
       # sheds load rather than stalling. Against a shared sandbox connection
       # that heuristic has nothing useful to shed — under full-suite load the
       # honest serialization wait crosses 50ms and entries fail with
       # "connection not available and request was dropped from queue after
       # ~101ms", which surfaces as a flaky assertion about batch results.
       #
       # Verified as the mechanism, not a guess: forcing queue_target: 8
       # reproduces that exact error with no load at all.
       #
       # Deliberately still bounded — the 15s checkout timeout is untouched, so
       # a genuine deadlock or a leaked connection still fails the run.
       queue_target: 5_000,
       queue_interval: 30_000

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :engram, EngramWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "JBTH+ZYHTDIRrr+N6s2ooO4ckeuJvolFrrF3N5KuC8vU75YeOgmr2beGWxrZq3Qi",
  server: false

# Use mock AWS KMS client in tests — never hits the network
config :engram, :aws_kms_client, Engram.AwsKmsMock

# Use mock embedder in tests — never hits Voyage AI
config :engram, :embedder, Engram.MockEmbedder

# Qdrant config for tests — disable retries so fire-and-forget Tasks
# (e.g. Notes.delete_note → Indexing.delete_note_index) fail fast and
# silently instead of retrying 3x with noisy warnings against localhost:6333.
# Tests that need real Qdrant interaction use Bypass and override :qdrant_url.
config :engram, :qdrant_collection, "engram_notes"
config :engram, :qdrant_retry, false

# Use in-memory ETS storage in tests — no DB I/O, no S3 required
config :engram, :storage, Engram.Storage.InMemory

# The account export is off by default; its tests turn it off where that matters.
config :engram, :account_export, true

# Disable Oban queues/plugins in test — jobs must be triggered explicitly via perform_job/2
# Use Oban.Testing.with_testing_mode(:inline, fn -> ... end) in tests that need inline execution
config :engram, Oban, testing: :manual

# JWT signing secret (Joken)
config :joken, default_signer: "test-jwt-secret"

# joken_jwks: use Erlang's built-in httpc adapter (no hackney required in tests)
config :tesla, JokenJwks.HttpFetcher, adapter: Tesla.Adapter.Httpc

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Clerk auth — disabled by default in tests.
# Individual tests that need Clerk start their own ClerkStrategy via start_supervised!
# and set these values in setup blocks.
config :engram, :clerk_jwks_url, nil
config :engram, :clerk_issuer, nil

# Paddle — sandbox fixtures, no live network calls. Client behaviour is Mox-mocked.
config :engram, :paddle_api_key, "pdl_apns_test_fake"
config :engram, :paddle_notification_secret, "pdl_ntfn_test_fake"
config :engram, :paddle_client_token, "live_token_test_fake"
config :engram, :paddle_personal_monthly_price_id, "pri_personal_monthly_test"
config :engram, :paddle_personal_annual_price_id, "pri_personal_annual_test"
config :engram, :paddle_starter_monthly_price_id, "pri_starter_monthly_test"
config :engram, :paddle_starter_annual_price_id, "pri_starter_annual_test"
config :engram, :paddle_pro_monthly_price_id, "pri_pro_monthly_test"
config :engram, :paddle_pro_annual_price_id, "pri_pro_annual_test"
config :engram, :paddle_env, "sandbox"
config :engram, :paddle_client, Engram.Paddle.ClientMock

# CIMD document transport. The mock keeps the CIMD policy tests (client_id
# binding, TTL, stale retention, first-contact race) off the network; the real
# transport is exercised directly against a local server in
# cimd_http_fetcher_test.exs, and the SSRF guard has its own suite.
config :engram, :cimd_fetcher, Engram.OAuth.Cimd.FetcherMock

# Clerk webhook — svix-style HMAC signing. Secret is base64 of "clerk-test-secret"
# (prefix `whsec_` is stripped before decoding per svix spec).
config :engram, :clerk_webhook_secret, "whsec_Y2xlcmstdGVzdC1zZWNyZXQ="
config :engram, :clerk_secret_key, "sk_test_fake_clerk_backend_api"
config :engram, :clerk_api, Engram.Auth.Clerk.ApiMock

# Email — tests configure with a Mox; default to NoOp for tests that don't
# care about email delivery.
config :engram, :email_provider, Engram.Email.NoOp

# The sender-level email pace (`Engram.Email.SendRate`) is off in tests that
# do not run against it: the suite sends far more than 4 a second.
config :engram, :email_send_rate, limit: 1_000_000

# Resend webhook — svix-style HMAC signing (same scheme as Clerk). Secret is
# base64 of "resend-test-secret" with the `whsec_` prefix per svix spec.
config :engram, :resend_webhook_secret, "whsec_#{Base.encode64("resend-test-secret")}"

# Default to local auth provider in tests
config :engram, :auth_provider, :local

# Stable test master key — 32 bytes of 0xAB, base64-encoded
config :engram,
  key_provider: Engram.Crypto.KeyProvider.Local,
  encryption_master_key: Base.encode64(:binary.copy(<<0xAB>>, 32))

# Onboarding wizard defaults for tests. Individual tests can override
# via Application.put_env/3 in their setup blocks.
config :engram, :billing_enabled, true

# Store every client log line, as CI does for the e2e log oracle. The filter
# tests pass `persist_all: false` explicitly.
config :engram, :client_logs_persist_all, true

# Limits enforced by default in test env so existing tests don't bypass.
config :engram, :limits_enforced, true

# Our own analytics event log (Engram.Analytics.EventLog); a test that wants
# it turns it on, and flushes its buffer by hand (`EventLog.flush/0`).
config :engram, :analytics_event_log, false
config :engram, :analytics_event_log_flush_ms, nil
config :engram, :analytics_event_log_flush_on_terminate, false

# Legal seeder skipped at boot in tests — SeederTest seeds per-case.
config :engram, :seed_legal_on_boot, false

# The language models (tens of MB) load lazily on first use anyway; warming them
# on every `mix test` boot buys nothing and slows the suite. The lang_detect
# tests exercise the real NIF and trigger the load themselves.
config :engram, :warm_lang_models, false

# Real span contexts (so trace-correlation logic is testable) but no
# export by default. `span_processor: :simple` (rather than the default
# `:batch`) registers the processor under the well-known `global` name
# (see otel_tracer_server:init_processors/2), which is what lets
# ClientSpanTest swap in an in-memory `:otel_exporter_pid` exporter via
# `:otel_simple_processor.set_exporter/2` and synchronously observe the
# exported span in the same test process (no batch flush delay/race).
#
# Same processor chain as prod (runtime.exs) so the scrubber is exercised.
# With more than one processor the SDK no longer auto-names the simple one
# `global`, so name it explicitly or set_exporter/2 finds nothing.
config :opentelemetry,
  traces_exporter: :none,
  processors: [
    {Engram.Observability.SpanScrubber, %{}},
    {:otel_simple_processor, %{name: :global}}
  ],
  sampler: :always_on

# OrphanSweep re-checks its point-orphan candidates after a grace window before
# deleting. Zero in tests: no suite should pay a real minute of sleep, and the
# race it guards is exercised directly via `:orphan_sweep_point_grace_fun`.
config :engram, :orphan_sweep_point_grace_seconds, 0

# `Qdrant.ensure_collection/2` memoises "this collection is ready" in
# :persistent_term, keyed on the base URL — which under test is a Bypass port.
# Ports are recycled: Bypass frees one on test exit and the OS reissues it, so a
# later test inherits an earlier test's marker, skips the HTTP call entirely and
# fails Bypass's exit check with "No HTTP request arrived at Bypass" — nowhere
# near the test that actually caused it. Off here so no marker is ever written.
# `QdrantEnsureCollectionMemoTest` re-enables it for its own cases.
config :engram, :ensure_collection_memo, false

# `Qdrant.keyword_vector?/1` would add a collection GET to every suite that
# turns the kwsearch feed on, cached on a recycled Bypass port. Its own tests
# turn it on.
config :engram, :qdrant_keyword_probe, false

# No boot-time ensure_collection against whatever Qdrant URL a test set.
config :engram, :qdrant_boot_ensure, false

# Sentry.Test (setup_sentry/1, pop_sentry_reports/0) needs its registry,
# which the SDK starts only in test mode. No DSN in test, so nothing is sent.
config :sentry, test_mode: true

# `Qdrant.ensure_collection/2` PATCHes storage/strict-mode drift on every
# existing collection, and `Engram.PromEx.Qdrant` polls the collection every
# 60s. Off for the suite so unrelated Bypass tests see no extra requests and
# nothing polls localhost:6333; their own tests opt back in per-process via
# `ServiceConfig.put_override/2`.
config :engram, :qdrant_reconcile_config, false
config :engram, :qdrant_collection_metrics, false
# `Engram.PromEx.Reliability`'s 30 s v3 verify lane poll: no sandbox owner
# for its query. `VerifyLane` tests call `refresh/0` and `behind?/0` directly.
config :engram, :verify_lane_poll, false
# `Engram.PromEx.Indexing`'s 30 s :indexing queue age poll: the same.
# `IndexingQueueAgeTest` calls `execute_queue_age/0` directly.
config :engram, :queue_age_poll, false
# EmbedNote's Qdrant pressure preflight: off for the same reason (it GETs
# /sys_metrics and /metrics); its tests opt in per-process.
config :engram, :qdrant_backpressure_preflight, false

# No Qdrant answers in tests, so the reconcile sweep's gate check
# (`Rebuild.qdrant_open?/0`) would read shut and queue no rebuild or keyword
# work. Tests of the gate itself turn it on.
config :engram, :reconcile_qdrant_gate, false

# Post-flip Qdrant sweep retries without waiting in tests.
config :engram, Engram.Crypto.UserDekRotation, qdrant_retry_ms: 0

# DEK rotation is refused unless switched on (#3198). The suite tests it, so it
# is on here; `Engram.Crypto.DekRotationGuardTest` switches it off.
config :engram, :dek_rotation_enabled, true

# Runtime config overrides (`Engram.ServiceConfig.Overrides`): off for the
# suite, so a flag read never queries `service_overrides` from a process the
# sandbox does not own and no test sees another's cached override. Its own
# tests opt in per-process via `ServiceConfig.put_override/2`.
config :engram, :service_overrides_enabled, false

# The app-supervised search gate is shared by every async test, and a suite
# runs far more searches at once than one user would. Gate behaviour is
# tested on per-test gates (`Engram.Search.GateTest`), so here it never binds.
config :engram, :search_gate,
  limit: 10_000,
  per_user: 10_000,
  max_waiting: 10_000,
  max_waiting_per_user: 10_000,
  admission_limit: 10_000,
  admission_per_user: 10_000,
  admission_max_waiting: 10_000,
  admission_max_waiting_per_user: 10_000

# Same for the vault tree gate (`Engram.Notes.TreeGateTest`).
config :engram, :vault_tree_gate, limit: 10_000, max_waiting: 10_000

# Same for the paged tree reads.
for gate <- [:vault_tree_walk_gate, :vault_tree_children_gate] do
  config :engram, gate,
    limit: 10_000,
    per_user: 10_000,
    max_waiting: 10_000,
    max_waiting_per_user: 10_000
end

# Same for the folder-create gate (`EngramWeb.FoldersCreateGateTest`).
config :engram, :folder_create_gate,
  limit: 10_000,
  per_user: 10_000,
  max_waiting: 10_000,
  max_waiting_per_user: 10_000

# The ChatGPT file import tool answers at once in tests instead of polling
# the job's results for up to 20 s (`Engram.MCP.Handlers`).
config :engram, :remote_import_wait_ms, 0

# An MCP download answers "preparing" at once instead of waiting for a worker.
config :engram, :download_copy_wait_ms, 0

# The keyword vector drop refuses a node that booted in the last 10 minutes
# (`Engram.KeywordStore.sparse_quiet/0`), which every test node did.
config :engram, :keyword_drop_quiet_ms, 0
