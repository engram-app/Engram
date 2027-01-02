# Context Doc: Environment Variables

_Last verified: 2026-10-03 (no CIMD var, CIMD is unconditional, see `connections-client-identity.md`)_

## Status
Live. Covers every var `config/runtime.exs` reads (`Engram.EnvVarDocsTest` fails the build when one lacks a row), plus vars read by helpers, `rel/env.sh.eex` and `entrypoint.sh`. Compile-time defaults come from `config/config.exs`, `config/dev.exs`, `config/test.exs`. Grep `runtime.exs` for the var name; line numbers drift.

## How runtime.exs is shaped (read this first)

- **`APP_SECRETS_JSON`**: prod ships ALL app secrets as one SSM SecureString blob (one KMS decrypt). `Engram.Secrets.unpack/2` expands it into the process env *before* every `System.get_env` below, so the individual var names still resolve. Self-host/dev leave it unset (no-op). Malformed JSON fails boot loudly.
- **Auth shape switch:** `AUTH_PROVIDER` (default `local`) selects self-host (built-in email/password) vs SaaS (`clerk`). Many vars below are required *only* when `clerk`.
- **Billing gate:** `billing_enabled` is derived, `auth_provider == :clerk and PADDLE_API_KEY != nil`. Self-host (or SaaS without a Paddle key) short-circuits the onboarding wizard.
- **Test guard:** blocks gated on `config_env() != :test` (storage, embedder, email, Paddle, key provider) so a developer's exported shell vars can't flip `mix test` onto real adapters.

---

## Core / Endpoint

| Variable | Default | Purpose |
|----------|---------|---------|
| `APP_SECRETS_JSON` | unset | Prod-only bundled-secrets blob, unpacked into env at boot. |
| `PHX_SERVER` | unset | Start the Phoenix server in a release (`bin/engram start`). |
| `PORT` | `4000` | HTTP listen port. |
| `PHX_HOST` | unset (`localhost` for URLs in dev) | Canonical host(s) for URL gen + CORS/WS origin. **Comma-separated; first entry is canonical**. When unset, CORS allows `*` and WS allows all (fine for self-host; a SaaS deploy fails closed if `PHX_HOST` is missing). |
| `PHX_SCHEME` | `https` prod / `http` dev | URL scheme. |
| `PHX_PORT` | `443` prod / `80` dev | URL port for generated links. |
| `DATABASE_URL` | dev: `engram:engram@localhost:5433/engram_dev` (docker-compose.dev.yml); required in prod | `ecto://USER:PASS@HOST/DATABASE`. |
| `POOL_SIZE` | `10` | Ecto pool size. |
| `MIX_TEST_PARTITION` | unset | Test env only. Suffixes the test database name (also on a `DATABASE_URL`) so `mix test --partitions N` gets one DB per partition. Read in `runtime.exs`, not `test.exs`, so it never changes compile-time config (that would force a full recompile in every CI job). |
| `LOG_LEVEL` | `debug` | Dev env only. Logger level; the Playwright e2e servers set `info` in CI. Read in `runtime.exs` for the same reason. |
| `LOG_DROP_UNSHIPPED` | unset (off) | `true` drops `:info`+ log lines that Fluent Bit would not ship to Loki, before the stdout handler formats them (`Engram.Logger.ShipFilter`). Saves web CPU; also removes those lines from the CloudWatch archive. Sentry still sees everything. Self-host keeps it off. |
| `MAINTENANCE_DATABASE_URL` | unset | Credential for `Engram.Repo.Maintenance`, the pool for work that legitimately spans tenants (orphan reaping, expiry sweeps, credential lookups that *discover* a user_id). **Unset is correct for self-host** — one box, one tenant, connecting as its own database owner; `Engram.Repo.maintenance/0` then resolves to `Engram.Repo` and callers read identically. Unset on a deploy where RLS *is* enforced means those sweeps are filtered to zero rows and report success, which `Engram.Repo.TenancyGuard` logs at boot. On SaaS it should connect as `engram_maintenance` (see `ENGRAM_MAINTENANCE_DB_PASSWORD`), not the migrator. |
| `ENGRAM_MAINTENANCE_DB_PASSWORD` | unset | Applied at boot by `Engram.Release.prepare_database/0` as `ALTER ROLE engram_maintenance PASSWORD` (a SCRAM verifier, never the plaintext), exactly like `ENGRAM_APP_DB_PASSWORD`. Unset or empty is a no-op. The role has no bypass attributes; its cross-tenant reach is the `maintenance_all` policy on each tenant table. Set only where `MAINTENANCE_DATABASE_URL` connects as `engram_maintenance`. |
| `ENGRAM_APP_DB_PASSWORD` | unset | Applied at boot by `Engram.Release.prepare_database/0` as `ALTER ROLE engram_app PASSWORD`. Set where `DATABASE_URL` connects as `engram_app` (SaaS: the RLS-enforced app pool). Unset or empty is a no-op. Read in `lib/engram/release.ex`. |
| `ENGRAM_METRICS_DB_PASSWORD` | unset | Applied at boot by `Engram.Release.prepare_database/0` as `ALTER ROLE engram_metrics_ro PASSWORD` (SCRAM verifier), the read-only role behind the Alloy pg_stat_statements DSN. The app never creates that role (prod made it by hand), so set-but-role-missing logs a warning and skips. Unset or empty is a no-op. SaaS prod only. |
| `MIGRATOR_DATABASE_URL` | falls back to `DATABASE_URL` | Credential for migrations and `prepare_database/0` (role creation, GRANTs, DDL), which `engram_app` cannot run. Read in `entrypoint.sh`, scoped per command. SaaS points it at the RDS master. |
| `MAINTENANCE_POOL_SIZE` | `2` | Pool size for the above, per node. Ignored unless `MAINTENANCE_DATABASE_URL` is set. Deliberately tiny: it serves a few cron jobs and never a request, and connections are the scarce resource on RDS (see `../engram-workspace/docs/context/prod-db-connection-budget.md`). |
| `ECTO_IPV6` | unset | `true`/`1` → connect to Postgres over IPv6. |
| `DATABASE_SSL` | off | `true` enables TLS to Postgres (required by AWS RDS) (via `RuntimeConfig.database_ssl/2`). |
| `DATABASE_SSL_MODE` | `verify_none` | `verify-full` → `verify_peer` + SNI + hostname check, trusting `DATABASE_SSL_CA_FILE` or else the OS store. |
| `DATABASE_SSL_CA_FILE` | unset (OS store) | PEM CA bundle for `verify-full`. AWS RDS roots are in no public store, so RDS needs `/app/certs/rds-global-bundle.pem` (shipped in the image). Missing file → boot error. |
| `SECRET_KEY_BASE` |, (required in prod) | Phoenix cookie/secret signing. To rotate, move the old value to `SECRET_KEY_BASE_PREVIOUS` in the same deploy, so in-flight Paddle checkout tokens (`Engram.Billing.CheckoutBinding`) still bind; then run `Engram.Billing.Reconciliation.run(7)` and bind any `:missing_local` subscription per `paddle-integration.md` (recovery). Pager cursors (`Engram.Pager`) still reset. |
| `SECRET_KEY_BASE_PREVIOUS` | unset | The old `SECRET_KEY_BASE` for 30 days (the checkout token max age) after a rotation; checkout tokens signed with it still verify. At least 32 bytes (the old key may be under 64: the prod runbook strips `+/=`). Remove it after the window. Logs `checkout_binding_verified key=previous` while it is in use. |
| `JWT_SECRET` |, (required in prod) | Joken default signer for internal JWTs. Boot fails under 32 bytes (`RuntimeConfig.jwt_secret!/1`). |
| `DNS_CLUSTER_QUERY` | unset | `dns_cluster` DNS query for BEAM node discovery. When set, the rate limiter auto-selects the distributed ETS + Phoenix.PubSub backend; unset → plain ETS. |
| `ENGRAM_NODE_ROLE` | unset (= runs every queue) | `web` \| `worker`, case- and whitespace-insensitive; any other value **raises at boot**. `web` supervises NO Oban queues on this node — it still enqueues, a worker executes. Opt-out on purpose: unset keeps the full queue list, so self-host and single-node deploys need no configuration. The closed set matters because the opt-out direction makes a typo silent otherwise — `wbe` would mean "run every queue" on a node meant to run none. A `web` node without `DNS_CLUSTER_QUERY` warns at boot (nothing would drain the queues, and `CheckpointNote`'s live-room guard is a `:global` lookup that needs the cluster). |
| `ECS_ENABLE_CLUSTER` | unset | Clustering gate in `rel/env.sh.eex`: when set, the release runs with `RELEASE_DISTRIBUTION=name` and `RELEASE_NODE=engram@<task IPv4>` so `DNS_CLUSTER_QUERY` can connect nodes. Unset (self-host, local) keeps the default short names, no clustering. The Dockerfile fails the build if `env.sh` lacks this gate (#710). |

> `RELEASE_COOKIE` is consumed by the Elixir release runtime (`rel/`/`mix release`), not read in `runtime.exs`.

| Variable | Default | Purpose |
|----------|---------|---------|
| `BEAM_BUSY_WAIT` | unset (BEAM default) | `none` exports `+sbwt none +sbwtdcpu none +sbwtdio none`. A scheduler with no work spins before sleeping, betting new work arrives sooner than a sleep/wake round-trip costs — correct on dedicated hardware, **inverted under a CFS quota**, where spinning consumes the same budget as real work and you can be throttled by threads doing nothing. Set `none` on a CPU-capped task; leave unset on bare metal / self-host, where busy-waiting genuinely lowers latency. Applies independently of `BEAM_SCHEDULERS` (it still takes effect when the quota is unreadable). Anything other than `none`/`default` is ignored with a warning. Read in `rel/env.sh.eex`, so `EnvVarDocsTest` does not enforce this row. Covered by `test/scripts/env_sh_scheduler_clamp_test.sh`. |
| `BEAM_SCHEDULERS` | unset (auto-detect) | Scheduler pool size — exports `+S N:N +SDcpu N:N`. Read in `rel/env.sh.eex`, **not** `runtime.exs`, so `EnvVarDocsTest` does not enforce this row. **Set it to the task's vCPU count on Fargate**, where CPU is enforced on the task's microVM and the container cgroup reports no quota, so auto-detection cannot work — prod ran 2 normal + 2 dirty-CPU schedulers on a 0.5-vCPU task because of this. Elsewhere (self-host, Docker, local) leave it unset; the cgroup quota is readable and auto-detection is correct. Non-numeric or `0` is ignored with a warning and falls back to detection. Covered by `test/scripts/env_sh_scheduler_clamp_test.sh`. |

## Frontend / Hosts / CORS

| Variable | Default | Purpose |
|----------|---------|---------|
| `ENGRAM_SAAS_FRONTEND_ORIGINS` | unset | Extra CORS/WS origins (comma-sep) for the Cloudflare Pages SPA + preview deploys. |
| `MCP_GATEWAY_ORIGINS` | unset (`[]`) | Hosted MCP gateways whose Worker sends an Origin (comma-sep; exact origin or `https://*.domain` subdomain wildcard), e.g. `https://smithery.ai,https://*.run.tools`. Read only by `McpOriginGuard`, so unlike the CORS list it opens nothing else. |
| `MCP_APP_ORIGINS` | unset (`[]`) | MCP Apps host sandbox origins the upload widget runs under (comma-sep; exact origin or `https://*.domain`). `Plugs.CORS` echoes them on the upload-link routes only (`POST /api/upload-links/redeem`, `/api/attachment-uploads/direct`, `/complete`, `/:id/part-urls`, `/api/logs`), never API-wide. `null` never matches. |
| `ENGRAM_HOST_REWRITE_ENABLED` | unset (`false`) | `true` enables `HostRewrite` plug for the dedicated `api.`/`mcp.engram.page` hosts. Self-host leaves unset → strict no-op. The two hosts are hardcoded in runtime.exs (prod only ever set them to their defaults). |
| `ENGRAM_SAAS_ONLY` | unset | `true` → `reject_unknown_hosts` in HostRewrite. |
| `ENGRAM_ALLOWED_EXTRA_HOSTS` | unset | Comma-sep extra allowed hosts. |
| `ENGRAM_FRONTEND_URL` | unset | Absolute SPA base URL for cross-origin OAuth `/authorize` 302 (post-eject). |
| `OPENAI_APPS_CHALLENGE` | unset | ChatGPT plugin-directory domain-verification token, served as plain text at `/.well-known/openai-apps-challenge` (`WellKnownController`). Public by design. Unset → 404 (self-host). |
| `GOOGLE_CONNECTED_APPS_TOKEN` | unset | Google Connected Console domain-verification token (the value inside the downloaded `google-connected-apps.json`, not the file), served as `{"verification_tokens": [token]}` at `/.well-known/google-connected-apps` (`WellKnownController`). Public by design. Unset → 404 (self-host). |
| `MUSE_CHALLENGE` | unset | Meta Muse connector-portal domain-verification token (the hex string at the end of the file URL, without `muse-challenge=`), served as plain text `muse-challenge=<token>` at `/.well-known/muse-challenge/<token>` (`WellKnownController`). Public by design. Any other token, or unset → 404 (self-host). |
| `ENGRAM_UPGRADE_URL` | `https://app.engram.page/#settings/billing` | Upgrade URL surfaced in 402 limit-exceeded responses. |
| `TRUST_CF_CONNECTING_IP` | `false` | Prod-only: trust `CF-Connecting-IP` for rate-limit client IP. Safe only under Cloudflare AOP `verify`. |

## Storage / Attachments

> **`STORAGE_BACKEND` code default is `s3`, except `database` in `MIX_ENV=dev`** so a fresh clone needs no MinIO. `s3` is the SaaS/prod (AWS S3) and standard self-host (MinIO) path. `database` (#297) is a self-host-only convenience that stores opaque ciphertext in the generic `storage_objects` table (NOT the removed `attachments.content` column). Unknown values raise at boot.

| Variable | Default | Purpose |
|----------|---------|---------|
| `STORAGE_BACKEND` | `s3` (dev: `database`) | `s3` or `database`. |
| `STORAGE_BUCKET` | `engram-attachments` | S3 bucket. |
| `STORAGE_STAGING_BUCKET` | unset | Private staging bucket for MCP staged uploads and direct download copies (plaintext, 1-day lifecycle, no CORS). Unset or empty: staged uploads are off entirely. Spec `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md`. |
| `STORAGE_EXPORT_BUCKET` | unset | Private, UNVERSIONED bucket for account export archives, so a delete is final. Unset or empty: `STORAGE_BUCKET` (self-host, dev). On SaaS the export stays off without it. `docs/context/account-export.md`. |
| `ACCOUNT_EXPORT_ENABLED` | unset (`false`) | Self-host only: `true` turns the account export on (Settings > Account). Leave it unset on SaaS, where the `account_export` service flag decides and this is only the fallback for an absent flag. |
| `OPENAI_FILE_HOSTS` | unset | Comma-separated extra exact hostnames the ChatGPT file import (`import_chat_files`, flag `mcp_file_params`) may download from, over https on port 443 only, without the owner check. Not needed for ChatGPT's own servers: subdomains of `oaiusercontent.com` are accepted, and so is an Azure Blob account Azure says is in OpenAI's tenant (`OPENAI_AZURE_TENANT_ID`). A file on any other host is refused on its own, counted by `engram_prom_ex_mcp_import_host_refused_total{reason}` with a `chat_file_host_refused` log line. Spec `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md` section 7.3. |
| `OPENAI_AZURE_TENANT_ID` | OpenAI's tenant | The Microsoft tenant id that must own the storage account a ChatGPT file comes from (`Engram.Attachments.BlobOwner`). Set it only if OpenAI moves tenants, which shows as `reason="owner_refused"` on that metric. |
| `STORAGE_ACCESS_KEY_ID` | unset | Static S3 key (MinIO/non-AWS). Leave unset on ECS to use the task role. |
| `STORAGE_SECRET_ACCESS_KEY` |, | Paired secret (required if access key set). |
| `STORAGE_REGION` | `auto` when `STORAGE_ACCESS_KEY_ID` is set; otherwise `AWS_REGION`, then `us-east-1` | S3 region. |
| `STORAGE_HOST` | unset | Endpoint host override for MinIO / non-AWS S3. |
| `STORAGE_SCHEME` | `https://` | Used only when `STORAGE_HOST` set. |
| `STORAGE_PORT` | `443` | Used only when `STORAGE_HOST` set. |
| `ATTACHMENT_VERIFY_V3_LIMIT` | `1` | Per-node concurrency of the `attachment_verify_v3` Oban queue (read-back verify of format-3, compressed attachments; about 48 MiB peak per job). A task-definition change, no release. Raise only if the node's memory allows (spec 2026-12-16-attachments-v3-compression.md section 6). Anything but a positive integer refuses to boot. |

## Embedding (Voyage / Ollama)

> Embedder default is `voyage` (`EMBED_BACKEND` defaults to `voyage`). `ollama` selects the self-host adapter.

| Variable | Default | Purpose |
|----------|---------|---------|
| `EMBED_BACKEND` | `voyage` | `voyage` or `ollama`. |
| `VOYAGE_API_KEY` | unset | Voyage AI key (used when backend = voyage). |
| `EMBED_MODEL` | (compile-time) | Override symmetric embed model. |
| `EMBED_DIMS` | (compile-time) | Override vector dimensions. Sent to Voyage as `output_dimension` ONLY when set, because the older models (`voyage-2`, `voyage-3-lite`, `voyage-law-2`, ...) reject that field and would 400 every embed. Set it only on a model that accepts it: the `voyage-4` family, `voyage-3-large`, `voyage-3.5`, `voyage-code-3`. |
| `DOC_EMBED_MODEL` | falls back to `EMBED_MODEL` | Asymmetric: doc-indexing model. |
| `QUERY_EMBED_MODEL` | falls back to `EMBED_MODEL` | Asymmetric: query model. |
| `DOC_EMBED_MODEL_FREE` / `DOC_EMBED_MODEL_PERSONAL` / `DOC_EMBED_MODEL_STARTER` / `DOC_EMBED_MODEL_PRO` | `voyage-4-lite` / `voyage-4-large` / `voyage-4-large` / `voyage-4-large` | SaaS (billing on) only: doc model by the note owner's plan (`Engram.EmbedModels`). Unset or blank reads the default. Self-host ignores them. |
| `QUERY_EMBED_MODEL_FREE` / `QUERY_EMBED_MODEL_PERSONAL` / `QUERY_EMBED_MODEL_STARTER` / `QUERY_EMBED_MODEL_PRO` | `voyage-4-large` on every plan (roadmap D15) | SaaS (billing on) only: query model by the searching user's plan. A `search_query_model` override wins. |
| `EMBED_429_SNOOZE_SECONDS` | `60` | Voyage-429 snooze (worker reschedules without burning an attempt). |
| `EMBED_SETTLE_SECONDS` | `30` | Settle debounce — a note must sit unedited this long before it embeds, collapsing a burst of saves into one Voyage call. Higher = cheaper, staler index. |
| `EMBED_AGENT_SETTLE_SECONDS` | `2` | Settle for a write made over MCP by an AI agent, which writes a whole note at once and searches for it seconds later. Capped at `EMBED_SETTLE_SECONDS`; blank reads the default. |
| `EMBED_SETTLE_MAX_WAIT_SECONDS` | `300` | Starvation ceiling — a continuously-edited note embeds at most this long after its first pending edit. Keep **>** `EMBED_SETTLE_SECONDS`. |
| `EMBED_DENSE_SETTLE_SECONDS` | `300` | Quiet time before a typed edit's dense (Voyage) pass (`EmbedNoteDense`). The keyword leg re-indexes on `EMBED_SETTLE_SECONDS`; semantic search lags an edit by up to this. Blank reads the default. |
| `EMBED_DENSE_MAX_WAIT_SECONDS` | `1800` | Ceiling for that dense pass while editing continues, from the first deferred save. Never below `EMBED_DENSE_SETTLE_SECONDS`. Blank reads the default. |
| `BACKGROUND_JOB_PRIORITY` | `low` | BEAM scheduler priority for embed/indexing job processes. `low` means a job runs only when no `normal` process — every Phoenix channel serving a live sync — is runnable, so a bulk upload cannot starve the user's own sync. Kill-switch: set `normal` to revert without a deploy if indexing ever starves under sustained load. Only `normal` and `low` are accepted; anything else raises at boot. |
| `ENVELOPE_COMPRESSION` | `true` | Compress-then-encrypt (#1872) for notes content/CRDT state, vault index, revision blobs and attachments (format 1). Kill switch: set `false` (or `0`) and restart; no release needed. New writes return to format 0; existing format-1 rows stay readable. Anything other than `true`/`1`/`false`/`0` raises at boot. |
| `EMBED_POISON_COOLDOWN_SECONDS` | `21600` (6h) | Cooldown parked on a note that exhausts its embed attempts, before `ReconcileEmbeddings` retries. Caps re-billing on permanently-failing notes. |
| `EMBED_TRANSIENT_COOLDOWN_SECONDS` | `300` | Shorter cooldown for *transient* failures (upstream unreachable / 5xx) so a provider blip doesn't strand notes for the full poison window. Effective recovery is bounded below by the 5-min reconcile sweep. |
| `EMBED_RECONCILE_BACKOFF_SECONDS` | `1800` (30m) | Preemptive cooldown stamped on every note `ReconcileEmbeddings` enqueues (#897) — makes backoff crash-independent (an OOM that skips the graceful poison stamp still can't re-enqueue immediately). Floored at 6 min (360 s) in code: it must exceed the 5-min reconcile cron interval, or a sweep's page loop re-selects what it just stamped. |
| `VOYAGE_RPM` | unset (no throttle) | Client-side cap, synthetic 429 before real call. |
| `VOYAGE_QUERY_RPM` | falls back to `VOYAGE_RPM` | Separate bucket for synchronous search. |
| `OLLAMA_URL` | (adapter default `http://localhost:11434`) | Ollama server (self-host). |
| `OLLAMA_NUM_CTX` | unset (model's own; 32k for voyage-4-nano, ~6 GB) | voyage-4-nano only: sent as `num_ctx` and `num_batch` per request. `8192` is ~1.3 GB. See `docs/context/voyage-4-nano-ollama.md`. |

## Vector DB (Qdrant)

> **`QDRANT_COLLECTION`, nuance.** `runtime.exs` only sets the config when the env var is present. The *fallback if unset* differs by source: dev/test config pin `engram_notes` (`config/dev.exs`, `config/test.exs`), but the module-level `Application.get_env(:engram, :qdrant_collection, "obsidian_notes")` fallback is **`obsidian_notes`** (`lib/engram/indexing.ex`, `lib/engram/search.ex`, `@default_collection` in `lib/engram/vector/qdrant.ex`). In prod the collection comes from the `QDRANT_COLLECTION` env var; the live prod collection is **`engram_notes`** (set explicitly). Net: never rely on the implicit fallback in prod, set `QDRANT_COLLECTION` explicitly.

| Variable | Default | Purpose |
|----------|---------|---------|
| `QDRANT_URL` | dev: `http://localhost:6334` (docker-compose.dev.yml); else `http://localhost:6333` | Qdrant base URL. |
| `QDRANT_COLLECTION` | env-driven; fallback `obsidian_notes` (module) / `engram_notes` (dev+test+prod) | Collection name. See nuance above. |
| `QDRANT_API_KEY` | unset | Qdrant Cloud key, used for every call that has no key of its own below. |
| `QDRANT_API_KEY_POINTS` | falls back to `QDRANT_API_KEY` | Key for reading the collection and reading and writing its points. A read-write key on this one collection is enough. |
| `QDRANT_API_KEY_MANAGE` | falls back to `QDRANT_API_KEY` | Key for creating, deleting and reconfiguring the collection, its payload indexes and named vectors, and for the server-wide `/quotas`, `/metrics` and `/sys_metrics`. Needs global manage access. A node with `_POINTS` and neither this nor `QDRANT_API_KEY` (a web node in a split fleet) skips those calls: another node must hold the manage key. A 401 or 403 logs `qdrant refused the API key` with the call's name. |
| `QDRANT_ACTIVE_CLUSTER` | retired | Ignored: Qdrant is always `QDRANT_URL`. `old` is silent; any other value logs a warning at boot. `QDRANT_URL_V2` / `QDRANT_API_KEY_V2` are ignored too. |
| `QDRANT_BINARY_QUANTIZATION` | on | Set `false` to disable BQ on non-AVX2 hardware. |
| `QDRANT_RECONCILE_CONFIG` | `true` | Kill switch: `false` = never PATCH the collection config (boot reconcile + poller strict-mode sync). |
| `QDRANT_RECONCILE_ON_DISK` | `true` | Kill switch: `false` = skip only the on-disk group (dense + sparse index on disk). |
| `QDRANT_STRICT_MODE` | `true` | Kill switch: `false` = reconcile sets `strict_mode_config.enabled=false` (no write refusals). |
| `QDRANT_STRICT_PROFILE` | unset (from the `QDRANT_URL` host) | `cloud` or `self_host`: which strict-mode hard limits the reconcile applies. `cloud` lets staging rehearse the Qdrant Cloud limits. |
| `QDRANT_BACKPRESSURE_PREFLIGHT` | `true` | Kill switch: `false` = EmbedNote never pauses for Qdrant pressure. |
| `QDRANT_MEMORY_LIMIT_BYTES` | unset | Qdrant container memory limit. Enables the heap pressure reading and the reserve-derived strict-mode memory limit. |
| `QDRANT_MEMORY_RESERVE_BYTES` | 268435456 (256 MiB) | Heap kept free below the memory limit (floor 256 MiB). |
| `QDRANT_STRICT_DISK_PERCENT` | 85 | Static strict-mode disk limit, used only when volume or collection size is unknown. |
| `QDRANT_STRICT_MEMORY_PERCENT` | 85 | Static strict-mode memory limit, used only when `QDRANT_MEMORY_LIMIT_BYTES` is unset. |
| `QDRANT_PREFLIGHT_MARGIN_POINTS` | 5 | EmbedNote pauses this many points below each strict-mode limit. |
| `QDRANT_REPLICATION_FACTOR` | unset (the server's default, one copy) | Copies of each shard a **new** collection is created with, for a Qdrant cluster of two or more servers. Never changes an existing collection. Prod does not set the flag `dense4_create`, so a collection the app creates there gets 16-bit vectors: set it first, or copy the collection by snapshot. |

## Search / Reranker

| Variable | Default | Purpose |
|----------|---------|---------|
| `RERANKER_BACKEND` | `none` | `jina` or `none`. |
| `JINA_URL` |, (required when `RERANKER_BACKEND=jina`) | Reranker URL. |
| `KEYWORD_FEED` | `off` | `on` also writes the kwsearch (Tantivy) keyword feed beside the sparse store (dual-write). Read by `Engram.RuntimeConfig.keyword_store/1`; anything but `on`/`off` refuses to boot. Self-host leaves it unset. |
| `KEYWORD_READ` | `sparse` | `tantivy` serves keyword search from kwsearch (needs `KEYWORD_FEED=on`, else refuses to boot); a kwsearch error, timeout or `not_ready` falls back to the sparse store. On prod and staging the switch is the `keyword_read` flag (reviewed flags PR), which wins over env; a flag of `tantivy` on a node without the feed reads sparse. Rolling back is setting it to `sparse`, but once the `keyword_sparse_write` flag has stopped the sparse writes, only after the notes skipped since are refreshed (`docs/context/qdrant-keyword-vector-drop.md`, "Undo before the drop"). Which kwsearch index is read is `kwsearch_read_gen`, a separate key. |
| `KEYWORD_SHADOW_RATE` | `0` | Share (0 to 1) of searches whose keyword leg also runs on kwsearch and is compared with the sparse store's top 10 (`Engram.KeywordStore.Shadow`); metrics only, never served. Needs `KEYWORD_FEED=on`. |
| `KEYWORD_STORE` |, (removed) | Refuses to boot if set: it switched writes and reads at once. Use `KEYWORD_FEED` and `KEYWORD_READ`. |
| `KWSEARCH_URL` |, (required with `KEYWORD_FEED=on`) | `https://` URL of the kwsearch service; plain HTTP is refused. |
| `KWSEARCH_CA_FILE` | unset | CA bundle the kwsearch listener certificate must chain to (`verify_peer`). Ignored when `KWSEARCH_CA_PEM` is set. |
| `KWSEARCH_CA_PEM` | unset | The same CA as inline PEM (for a secret injected as env, e.g. ECS `secrets`); wins over `KWSEARCH_CA_FILE`. A value holding no certificate refuses to boot. Public cert, not secret, but usually stored beside the token keys. |
| `KWSEARCH_TOKEN_KEYS` |, (required with `KEYWORD_FEED=on`) | HMAC keys for the per-request kwsearch tokens: `current` or `current,next` during a rotation. Secret. |
| `KWSEARCH_TIMEOUT_MS` | `1000` | kwsearch search receive timeout; past it a search reads the sparse store for its keyword leg (hybrid goes dense-only only if that fails too). |
| `KWSEARCH_BREAKER_FAILURES` | `5` | kwsearch legs in a row that time out, 5xx, 429 or fail to connect before the circuit breaker opens (`KeywordStore.Tantivy.Breaker`). |
| `KWSEARCH_BREAKER_OPEN_MS` | `30000` | How long the open breaker skips kwsearch (searches go straight to the fallback) before one probe leg. |
| `KWSEARCH_FEED_MAX_AGE_H` | `48` | Hard maximum age of a `keyword_feed` row (`TrimKeywordFeed`). The F2 horizon, confirmed by Todd 2026-11-26 (applied rows go after 10 minutes). |
| `KWSEARCH_SNAPSHOT_RETENTION_DAYS` | `30` | kwsearch snapshot retention; `keyword_deletions` rows are kept this plus 7 days. |
| `KWSEARCH_FEED_DB_PASSWORD` | unset | Password of the `kwsearch_feed` reader role, applied as a SCRAM verifier on boot when the feed is on. Secret. |

## Auth (local / Clerk)

| Variable | Default | Purpose |
|----------|---------|---------|
| `AUTH_PROVIDER` | `local` | `local` (built-in email/password) or `clerk` (SaaS JWKS). |
| `ENGRAM_DEFAULT_REGISTRATION_MODE` | `invite_only` | Self-host registration default: `closed` / `invite_only` / `open`. |
| `ENGRAM_SETUP_TOKEN` | unset (random, printed at boot) | Fixed first-run setup token (16+ chars) for claiming the admin account; for CI/e2e/dev. Only used while no admin exists, never logged. See `self-host-setup-token.md`. |
| `CLERK_JWKS_URL` |, (required if clerk) | Clerk JWKS endpoint. |
| `CLERK_ISSUER` |, (required if clerk) | Clerk issuer. |
| `CLERK_PUBLISHABLE_KEY` |, (required if clerk) | Clerk publishable key. |
| `CLERK_SECRET_KEY` | unset | Backend API key (`sk_*`), revoke duplicate signups (pricing v2 §A). |
| `CLERK_WEBHOOK_SECRET` | unset | Verifies inbound svix signatures (`whsec_*`). |
| `CLERK_AUTHORIZED_PARTIES` | unset (passthrough) | Comma-sep `azp` allowlist. |

## Encryption / Key Provider

| Variable | Default | Purpose |
|----------|---------|---------|
| `KEY_PROVIDER` | `local` | `local` or `aws_kms`. |
| `ENCRYPTION_MASTER_KEY` | unset (dev: a public dev-only key, `Engram.RuntimeConfig.dev_encryption_master_key/0`) | Master key for wrapping per-user DEKs (local provider). Prod refuses to boot with the dev key. |
| `ENCRYPTION_MASTER_KEY_PREVIOUS` | unset | Old master key during rotation. |
| `ENCRYPTION_MASTER_KEY_VERSION` | `1` | Master key version. |
| `DEK_CACHE_TTL_MS` | `3600000` (1h) | DEK cache TTL. |
| `BOOT_CANARY_ENABLED` | on | `false` disables the boot canary during master-key rotation window. See `encryption-operations.md`. |
| `DEK_ROTATION_ENABLED` | off | Only exactly `true` allows a per-user DEK rotation. Leave it unset: a rotation is not complete yet, and version history would become unreadable (#3198). See `encryption-operations.md`. |
| `AWS_KMS_KEY_ID` |, (required if `KEY_PROVIDER=aws_kms`) | KMS CMK id. |
| `AWS_REGION` |, (required for KMS; also S3 region fallback) | AWS region. |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | unset | Static KMS creds; unset on ECS → task role. |

## Email (Resend)

> Default provider is NoOp; Resend activates when `RESEND_API_KEY` is set (non-test only).

| Variable | Default | Purpose |
|----------|---------|---------|
| `RESEND_API_KEY` | unset | Activates `Engram.Email.Resend`. |
| `EMAIL_FROM` | unset | From-address override. |
| `RESEND_WEBHOOK_SECRET` | unset | `whsec_*` for `POST /webhooks/resend` (bounce/complaint). Unset → endpoint rejects all events. |

## Billing (Paddle — MoR)

Paddle is the Merchant-of-Record. Server keys gate API calls; the client token feeds the Paddle.js overlay; price IDs are **split monthly/annual per tier** (not a single `PADDLE_<TIER>_PRICE_ID`). See `docs/context/paddle-integration.md`. All Paddle config is non-test-only.

| Variable | Default | Purpose |
|----------|---------|---------|
| `PADDLE_ENV` | `sandbox` | `sandbox` or `production`. |
| `PADDLE_API_KEY` | unset | Server-side key; also gates `billing_enabled`. |
| `PADDLE_NOTIFICATION_SECRET` | unset | Webhook signing secret. Comma-separated to rotate (`old,new`); see `Engram.Webhooks.Paddle`. Unset rejects every Paddle webhook with 400. |
| `PADDLE_CLIENT_TOKEN` | unset | Public token for the overlay. |
| `PADDLE_PERSONAL_MONTHLY_PRICE_ID` | unset | Personal monthly `pri_*`. Unset hides the Personal plan in the web app. |
| `PADDLE_PERSONAL_ANNUAL_PRICE_ID` | unset | Personal annual `pri_*`. |
| `PADDLE_STARTER_MONTHLY_PRICE_ID` | unset | Starter monthly `pri_*`. |
| `PADDLE_STARTER_ANNUAL_PRICE_ID` | unset | Starter annual `pri_*`. |
| `PADDLE_PRO_MONTHLY_PRICE_ID` | unset | Pro monthly `pri_*`. |
| `PADDLE_PRO_ANNUAL_PRICE_ID` | unset | Pro annual `pri_*`. |

## Limits & Plan Enforcement

> Per-tier numeric limits are NOT individual env vars anymore. They are defined by `Engram.Billing.LimitKeys` and overridden via generated `ENGRAM_<TIER>_<KEY>` env vars parsed at boot. Bad values fail boot. Old knobs `REGISTRATION_ENABLED`, `MAX_ATTACHMENT_SIZE`, `MAX_STORAGE_PER_USER`, `MAX_NOTE_SIZE`, `RATE_LIMIT_RPM` are **gone**, migrated to LimitKeys.

| Variable | Default | Purpose |
|----------|---------|---------|
| `ENGRAM_LIMITS_ENFORCED` | derived (`clerk` + Paddle key) | `true`/`false` override of plan-limit enforcement. |
| `ENGRAM_<TIER>_<KEY>` | unset | Per-tier limit overrides (e.g. `ENGRAM_FREE_MAX_NOTES`); names come from `LimitKeys.env_var_names/0`. |
| `SERVICE_FLAGS_APPCONFIG_APPLICATION`, `SERVICE_FLAGS_APPCONFIG_ENVIRONMENT`, `SERVICE_FLAGS_APPCONFIG_PROFILE` | unset | SaaS prod: AWS AppConfig ids of the reviewed flags file (`Engram.ServiceConfig.Flags`), read with the task role in `AWS_REGION`. With the application id set, a missing id or region refuses to boot. See `service-flags.md`. |
| `SERVICE_FLAGS_FILE` | unset | Staging: path of the reviewed flags file (`/etc/engram/service_flags.json`), re-read every 60 s. Self-host sets neither and keeps DB overrides for every key. |
| `INDEX_REBUILD` | `off` | The one-time v5 index rebuild switch (`Engram.Rebuild`): `off`, `dry_run` or `on`. `off`: the index version sweep rebuilds only up to the pinned pre-v5 versions, so a stamp bump rebuilds nothing. `dry_run`: `RebuildDryRun` writes `rebuild_manifest`, pins each vault's BM25 avgdl and sets the ledger budget (1.15x the estimate), with no Voyage or Qdrant calls. `on`: rebuilds to the build's versions against that budget; a debit past it halts the pass and the mode reads `off` until a new budget (dry run) is sealed. A budget belongs to one chunker version: once `chunk_2x` turns on, `on` reads `off` until a dry run seals one for chunker 6. |
| `REBUILD_LAST_USERS` | (empty) | Comma-separated user ids the v5 pass rebuilds last, whatever their plan (`Rebuild.rebuild_order/1`, Oban priority 9). Everyone else goes paid (6), Free active in 30 days smallest first (7), other Free (8). A malformed id refuses to boot. |
| `QDRANT_DELETED_THRESHOLD` | `0.2` | Qdrant optimizer `deleted_threshold` the layout reconcile keeps on the collection (`QdrantLayout`): the deleted-points fraction that triggers a segment vacuum. A number from 0 to 1; anything else refuses to boot. |
| `BM25_B_MERGED` | `0.25` | BM25 `b` (length normalization) for merged, capped chunks (`Indexing`). A number from 0 to 1; anything else refuses to boot. |
| `TENANT_IDF_MIN_POINTS` | `1000` | Points a user needs before `TENANT_IDF` computes keyword IDF over that user's own points (`Search`). A non-negative integer. |
| `KEYWORD_REFRESH` | `true` | Boot default of the keyword-vector refresh kill switch (`:keyword_refresh`, `RefreshKeywordVectors.enabled?/0`). `false`: queued `RefreshKeywordVectors` jobs snooze 300 s before any Qdrant call and the `ReconcileEmbeddings` keyword sweep queues and stamps nothing, from the first boot, with no rpc. A runtime override (`ServiceConfig.override(:keyword_refresh, true, ...)`) still wins; clearing it goes back to this value. `EmbedNote` (user edits) never reads it. Anything other than `true`/`1`/`false`/`0` refuses to boot. See `index-version-self-heal.md`. |
| `LEGACY_FILTER_FIELDS` | `true` | `true`: every Qdrant filter also matches the v3 `*_hmac` payload fields and the legacy payload indexes are kept, for a collection that may still hold points written before the v5 layout (self-host). `false` only once no such point is left (SaaS prod after the v5 pass): filters, indexes and the DEK rotation sweep are v5-only, and on Qdrant 1.19.2+ with a tenant-layout collection the reconcile moves it to the per-tenant HNSW graph (`m: 0`, `payload_m: 16`). New points are always written in the v5 layout (UUIDv5 ids, short-key payload, chunk text in Postgres). |
| `ATTACHMENT_MIME_BYPASS` | off (gate ON) | `true` disables the executable-extension blocklist. |
| `RATE_LIMIT_AUTH_OVERRIDE` | ignored unless `CI=true` | Auth-limiter override for CI/E2E only. |
| `PRE_AUTH_RATE_LIMIT_OVERRIDE` | ignored unless `CI=true` | Pre-auth (vault-pipeline) limiter override for CI/E2E only. |
| `CRDT_MSG_RATE_LIMIT_OVERRIDE` | ignored unless `CI=true` | `CrdtChannel` per-message budget override for CI/E2E only. |
| `CLIENT_LOG_LINE_BUDGET_OVERRIDE` | ignored unless `CI=true` | `/api/logs` per-device line budget (default 500 stored lines per 10m; the per-user total is 4x) override for CI/E2E only. With `CI=true` the backend also stores every client log line, not just warn/error and the `Engram.Logs.PersistPolicy` allowlist (`Engram.RuntimeConfig.client_logs_persist_all?/2`; self-host stores everything too). On SaaS (no `CI`) the `client_logs_stop_writes` override can stop row writes, see `client-logs-loki-only-on-saas.md`. Retention is `:client_logs_retention_days` in config.exs (7). |
| `CRDT_HS_RATE_LIMIT_OVERRIDE` | ignored unless `CI=true` | `CrdtChannel` handshake budget override for CI/E2E only. |
| `VAULT_CREATE_RATE_LIMIT_OVERRIDE` | ignored unless `CI=true` | Per-vault `crdt_create` runaway cap (default 2,000/min; the 10-minute window, 10x, follows it) for CI/E2E only. |
| `CI` | unset | `true` unlocks the five rate-limit overrides above. |

> The canonical list of overridable limiters is
> `Engram.RuntimeConfig.rate_limit_overrides/0` — runtime.exs walks it, and a
> unit test pins the env var names. Add a limiter override there, not by
> copying a block into runtime.exs.

## Sync / CRDT fan-out

| Variable | Default | Purpose |
|----------|---------|---------|
| `FANOUT_PACING_ENABLED` | unset (pacing **on**) | `false` falls back to unpaced inline broadcast per note, the instant-rollback lever for the vault-channel fan-out pacer (#1002). Read into app config at boot; `Engram.Notes.FanoutPacer` reads that config per call, so flipping it without a new task needs a remote-console `Application.put_env`. The cold-queue depth gauge exists (`..._fanout_pacer_queue_depth`, `Engram.PromEx.Reliability`); check it before using this lever. |

## Note history (#1710)

| Variable | Default | Purpose |
|----------|---------|---------|
| `HISTORY_RECORDING` | `false` in prod (on elsewhere) | `true` turns on note version recording in prod. Stays off until DEK rotation rewraps history (#1713) and the orphan sweep walks `revisions/` (#1715). See `docs/context/note-revisions-history.md`. |
| `HISTORY_SESSION_GAP_MINUTES` | `10` | Idle minutes after which the next save starts a new version. |

## Observability (Sentry / PostHog / Pyroscope / Metrics)

Each block is opt-in: unset → no-op (dev/test/self-host emit nothing).

| Variable | Default | Purpose |
|----------|---------|---------|
| `METRICS_AUTH_TOKEN` | unset | Bearer guarding the PromEx `/metrics` scrape. Unset → `MetricsAuth` plug fails closed (endpoint disabled). |
| `SENTRY_DSN` | unset | Sentry error tracking. |
| `RELEASE_SHA` | unset | Sentry release tag, must match `getsentry/action-release`. |
| `POSTHOG_API_KEY` | unset | Server-side PostHog capture. |
| `POSTHOG_HOST` | `https://us.i.posthog.com` | PostHog ingest host. |
| `POSTHOG_ERASURE_API_KEY` | unset | Separate, write-scoped PostHog key for `Engram.Observability.PostHog.delete_person/1`, called from account hard-delete (GDPR Art. 17). Deliberately not `POSTHOG_API_KEY`, that one stays capture-only/read-only. |
| `POSTHOG_PROJECT_ID` | unset | PostHog project id for the erasure API (`/api/projects/:id/persons/`). Erasure no-ops when either this or `POSTHOG_ERASURE_API_KEY` is unset, self-host/dev. |
| `GRAFANA_PYROSCOPE_URL` | unset | Enables continuous CPU profiling. |
| `GRAFANA_PYROSCOPE_USERNAME` |, (required if Pyroscope URL set) | Pyroscope username. |
| `GRAFANA_AGENT_TOKEN` |, (required if Pyroscope URL set) | Pyroscope push token. |
| `PYROSCOPE_APP_NAME` | `engram-saas-prod` | Pyroscope app label. |
| `HOSTNAME` / `ECS_TASK_ID` | `unknown` | Pyroscope instance label. |
| `PYROSCOPE_SAMPLE_INTERVAL_MS` | `10` | Profiler sample period. Lower = finer profiles, more CPU, this knob is why prod CPU jumped, see `../engram-workspace/docs/context/pyroscope-cpu-profiler-prod-regression.md`. Prod sets `2000`. |
| `PYROSCOPE_PUSH_INTERVAL_MS` | `10000` | How often collected profiles are pushed. |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | unset | **Master switch for tracing** — unset → OTel is a no-op. Prod points it at the Alloy sidecar on loopback; Alloy forwards to Tempo. |
| `ENGRAM_OTEL_SAMPLE_RATIO` | `1.0` | Head-sampling ratio, tunable without a code deploy. Applies *after* `Engram.Observability.TraceSampler` drops health-check/scrape traffic (~96% of span volume) at the root — under `:parent_based` a root `:drop` cascades, so probe traces never build children. |
| `TELEMETRY_HMAC_KEY_USER_ID` | unset (per-boot random + warning) | HMAC key for hashing user ids in metric labels/logs — **distinct from any encryption key**. SaaS prod + staging set it via SOPS so `user_id_hmac` correlates across restarts; unset still never leaks plaintext ids, it just breaks correlation across reboots. **Must be set, and the same on every node, where Clerk is used:** it also keys the ids of just-deleted accounts (`Engram.Accounts.DeletedIdentities`), and rows written under another key no longer match. |
| `HMAC_KEY_ANALYTICS_ID` | unset (per-boot random) | Keys `Engram.Observability.PostHog.analytics_id/1` — a pseudonymous id derived from a user's email for PostHog. Separate secret from `TELEMETRY_HMAC_KEY_USER_ID` on purpose (domain separation). SaaS prod sets it via SOPS so the id is stable across restarts; self-host/dev leave it unset since analytics is off anyway (no `POSTHOG_API_KEY`). Non-rotating by design — rotating it re-identifies every person in PostHog. |

## Notes on removed / migrated vars

- `REGISTRATION_ENABLED` → replaced by `ENGRAM_DEFAULT_REGISTRATION_MODE` + `Engram.Instance.registration_mode/0`.
- `MAX_ATTACHMENT_SIZE`, `MAX_STORAGE_PER_USER`, `MAX_NOTE_SIZE`, `RATE_LIMIT_RPM` → moved into `Engram.Billing.LimitKeys` (per-tier; override via `ENGRAM_<TIER>_<KEY>`).
- Legal version/hash env vars → dropped; legal docs now live in the `terms_versions` table seeded from `priv/legal/legal-manifest.json`.

## References
- Runtime config (source of truth): `config/runtime.exs`
- Compile-time defaults: `config/config.exs`, `config/dev.exs`, `config/test.exs`
- Module-level Qdrant collection fallback: `lib/engram/indexing.ex`, `lib/engram/search.ex`, `lib/engram/vector/qdrant.ex`
- Limit keys: `Engram.Billing.LimitKeys`
- Paddle: `docs/context/paddle-integration.md`
- Encryption: `docs/context/encryption-operations.md`
