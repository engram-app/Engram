# Context doc index

Trigger → doc. Not auto-loaded: agents grep this file before non-trivial work in an area. Add every new doc's trigger line HERE, never to CLAUDE.md/AGENTS.md.


Grouped index into `docs/context/`. Each entry is a trigger → doc; read the doc itself for full detail.

**Architecture & Decisions**
- Lowercasing or normalizing a stored key (names, paths, links, emails, slugs, frontmatter), or bumping OTP/Elixir and the Unicode version → `docs/context/unicode-key-freeze.md`
- Writing raw DML in a migration on a tenant table (FORCE RLS makes it a silent 0-row success; dev/CI superuser hides it; `migration_rls_lint_test`) → `docs/context/migrations-force-rls-data-dml.md`
- Adding or changing a cap on what one note costs (10 MB size, chunks, links, tags, outline, `get_notes` bytes), or a huge/hostile note blowing memory or CPU → `docs/context/document-bounds.md`
- Writing or reading the `folders` table or `folder_ref_id`: the root row, which writers keep stored paths, explicit folders vs markers, when a reference or `name_stamp` is trustworthy → `docs/context/folder-rows-writers-and-reads.md`
- History of the 2026-10 `notes`/`chunks` reshape (table split, `note_bodies`, `chunk_points`; finished, archived) → `docs/context/archive/notes-chunks-hyperopt.md`
- The daily recap re-queues the same over-cap notes, a recap or version rebuild returns `:over_budget`, `maintenance_refused_total`, or a user never gets budget-swept → `docs/context/index-version-self-heal.md` (refused keep-dense pass section)
- Changing chunking, tokenizing or what the keyword leg encodes (version stamps, the reconcile sweep, why "run X per vault after deploy" is a defect) (also: why quoted-phrase pairs were dropped, the query-time phrase check, the disk-peak trap of the in-place rewrite) → `docs/context/index-version-self-heal.md`
- Adding a backfill that must reach existing rows (`Engram.DataMigration`, completion ledger, `any_row?`, `:done` semantics, why not an operator command) → `docs/context/data-migrations-ledger.md`
- Sizing a DataMigration backfill's WAL/disk cost for prod, or a staging WAL measurement that looks cheap (staging touches a big share of a small table per checkpoint, so full-page images are shared; match density, not rows/min) → `docs/context/backfill-wal-projection.md`
- Backend component map, key patterns (RLS, adapters, NIFs, caches), data flow, deployment modes → `docs/context/backend-architecture.md`
- Writing or reviewing a migration long form (squawk locally, `# safety_assured:`, PG18 patterns, baseline regen wipe, self-host preflight, migration tooling locations, IdWindows sweeps) → `docs/context/migrations-playbook.md`
- `migration gates` fails after a rebase with "drops detected but no migrations newer than base ref" (the PR's unmerged migration sorts before main's newest; renumber it, never weaken the gate) → `docs/context/migrations-playbook.md`
- Account export (Settings > Account zip): the `account_export` switch, `STORAGE_EXPORT_BUCKET` and what that bucket needs, restart and cleanup rules, rollback order, "too large", zip64, what counts against the quota → `docs/context/account-export.md`
- Adding a log line: levels, log categories, `with_category`, Loki vs CloudWatch sinks, LogQL field names, runtime debug toggle → `docs/context/logging-conventions.md`
- Elixir decision audit, library deps, infra checklist (partially superseded — read inline corrections) → `docs/context/elixir-architecture-decisions.md`
- RLS policy set (12 tenant tables, `api_keys_discovery`, `maintenance_all`), DB roles, `with_tenant`/`cross_tenant`/`maintenance()`/`skip_tenant_check` semantics → `docs/context/database-schema-rls.md`
- Adding a tenant table (needs its own `maintenance_all`), the `MAINTENANCE_DATABASE_URL` credential, why it is not BYPASSRLS → `docs/context/maintenance-db-role.md`
- `api_keys_discovery` policy (why `api_keys` stays in the tenant set; never roll back 20260918120000) → `docs/context/rls-cutover-breaks-api-key-auth.md`
- Retiring a column in stages: never switch reads AND stop writes in one release → `docs/context/migrate-data-rollback-trap.md`
- Touching `RedactFilter` or logging near a vault path (drop the dep message, never scrub it; a raising primary filter disables ALL redaction node-wide) → `docs/context/log-redaction-boundaries.md`
- Writing a `use` macro that injects GenServer callbacks (`__before_compile__` defs lose to `defoverridable` defaults, silently) → `docs/context/before-compile-defoverridable-trap.md`
- Reading `TenancyGuard`'s boot line / re-verifying RLS enforcement on a deploy, or touching the probe (`:savepoint` outermost, sandbox can't test it, `reltuples`, `$1::regclass`) → `docs/context/rls-tenancy-probe-boot-log.md`
- Widening a column type without rewriting the table (`varchar[]` → `text[]` DOES rewrite; how to measure with relfilenode; when `# squawk-ignore-file` is justified) → `docs/context/migration-column-type-rewrites.md`
- A contract migration dropped a big column but disk did not free, or a storage alert after a `DROP COLUMN` (TOAST keeps dropped values until a rewrite; measure, then one `pg_repack`), or running/aborting the `notes_repack` one-off (`Engram.Release.NotesRepack`, flags-PR trigger, runbook) → `docs/context/dropped-column-toast-residue.md`
- All env vars by category → `docs/context/environment-variables.md`
- Flipping a kill switch, the plugin floor or a paused account on SaaS/staging (a PR to the reviewed engram-infra flags file, not an rpc; `{:error, :managed_by_flags}`), flag vs DB precedence, verifying a flip in Loki, the folder marker delete runbook → `docs/context/service-flags.md`
- Undoing a delete, the web Trash page (`/api/trash`, delete forever, empty trash), `delete_op_id`/`restore_deleted`, trash retention (`trash_retention_days`, `Engram.Trash`, 28 days and 30 for older deletions), or writing `deleted_at: nil` on an attachment (the GC revive race, #2195) → `docs/context/safer-delete-trash-ops.md`
- ALB 5xx with `dropped from queue` on unrelated requests, one tenant's burst starving the web pool, `next_seq!` vault-lock convoy, or proposing pool_size / PgBouncer / RDS Proxy as the fix (also: why staging can't reproduce it) → `docs/context/vault-write-pool-starvation-2026-10-31.md`
- Rate limiter + `ai_searches_per_day` budget: BEAM-only (Hammer ETS + PubSub), zero Redis; why NOT Mnesia → `docs/context/rate-limiter-architecture.md`
- Gating API keys or MCP by plan, re-adding a connection cap, or "is the API Pro-only?" (no: keys work everywhere on every tier; one cost meter + rate limits; removing a limit key needs no migration) → `docs/context/api-access-and-mcp-limits.md`
- Adding a plan-limit / abuse gate as a plug, or a Free cap is not firing for a user clearly over it (a `request_path` guard cannot see MCP — every tool is one route, named in the JSON-RPC body) → `docs/context/mcp-bypasses-path-shaped-plugs.md`
- Proving a limit is actually WIRED (delete the gate line and re-run; a green suite means unproven) → `docs/context/mcp-bypasses-path-shaped-plugs.md`
- Reading a plan limit as a NUMBER, or a `-1` operator override made a user MORE restricted (`effective_limit/2` returns four spellings of "no limit" — use `Billing.cap/2` / `granted?/2`) → `docs/context/limit-sentinel-decoding.md`
- Adding a top-level route / Plug.Static mount / Phoenix scope / Cloudflare rule, and wondering if it can collide with a vault name (it cannot — vault URLs are `/v/:slug`; the old `@reserved_slugs` list is deleted) → `docs/context/vault-url-prefix-and-collision-surface.md`
- Making a route edge-cacheable, or adding a host/path to the Cloudflare Cache Rule (headers that vary by request poison a shared entry; `Vary` is ignored) → `docs/context/edge-cache-request-varying-headers.md`

**Sync & CRDT**
- Changing how frontmatter is WRITTEN (YAML quoting, list style, key order or dedupe, float format, Ymlr), or the plugin/web/backend render a property differently, or a property vanishes on save (quoted or numeric key, `frontmatter_order`), or a format-only change re-embeds, or running the stored-frontmatter normalization pass (`NormalizeFrontmatter`, flag `frontmatter_normalize`) → `docs/context/canonical-frontmatter.md`
- Changing the frontmatter fence rule (`---` open/close, BOM, CRLF), or web/backend/Obsidian disagree on what is frontmatter (Rust copy, TS copy, shared fixture table) → `docs/context/frontmatter-fence-rule.md`
- Writing a delete/rename tombstone, broadcast or old path built from a note's stored `path_*` after folders can move without cascading (folder write stop, issue 2523 stage S5): use `Location.shown_path/3`, because the plugin applies catch-up deletes BY PATH and a stale path trashes an unrelated note → `docs/context/tombstone-shown-path-plugin-deletes-by-path.md`
- Server-side sync protocol: seq change-log, `crdt_catchup_since` page builder, manifest, realtime channel (start here for sync work) → `docs/context/sync-protocol.md`
- Phoenix Channel events, conflict flow, plugin integration → `docs/context/channel-event-contract.md`
- Parallelising channel work (`Task.async_stream`) without starving the DB pool / killing the channel → `docs/context/channel-parallelism-db-pool.md`
- Unit-suite flake `could not checkout the connection owned by #PID` (sandbox shares the owner's connection — `pool_size` is NOT the lever) → `docs/context/channel-parallelism-db-pool.md`
- FanoutPacer hot/cold rules, why a note won't warm to HOT, testing it without flaking → `docs/context/fanout-pacer-hot-cold-and-testing.md`
- Web app: text typed offline is not sent, sign-out asks about (or loses) unsent changes, or you are adding an op to the saved queue → `docs/context/web-unsent-changes.md`
- A web-app rename reverts to its old path, or you are adding a write path that moves a note's row → `docs/context/crdt-create-is-a-rename.md`
- A rename rewrite changed a link it should not have, left one unchanged (body, canvas card or property), or you are writing `note_links` rows or reading their `inserted_at` → `docs/context/link-rewrite-link-age.md`
- Who owns note→path identity (`filemeta_v0` map is authoritative; claim before the row moves, outside any transaction) → `docs/context/crdt-identity-authority.md`
- The per-vault index room (`filemeta_v0`): wire, projection onto `notes.path_*`, a note at two index paths ("claimed by more than one path", `index_duplicate_heal`), why it drains with no off switch → `docs/context/crdt-index-room.md`
- Web tasks OOM-kill in a loop minutes after start, binary memory jumps to ~1 GB with flat heap (CRDT index room tail replay on bind; do not deploy during a bulk sync) → `docs/context/web-oom-index-room-tail-replay-2026-10-29.md`
- A prod CPU profile (Pyroscope) comes back empty, or you need the profile labels for web or workers → `docs/context/web-oom-index-room-tail-replay-2026-10-29.md` "Key Commands"
- A CRDT room won't go away, resident rooms climb, or tuning `CRDT_IDLE_EXIT_MS`/`CRDT_MAX_RESIDENT_ROOMS` → `docs/context/crdt-room-lifetime-and-drain.md`
- Process memory or binary memory stays high after sync work, a room/timer/channel/connection "holds" a note or a large WebSocket frame it no longer uses, which process type holds it (`websocket_process_binary_*` gauges), collecting after a frame over 256 KB (`EngramWeb.LargeFrame`), or adding a long-lived process that touches whole notes (hibernate after; measure with `process_info(pid, :binary)`) → `docs/context/process-binary-residency.md`
- Background worker processed stale note content (facade vs `authoritative_content`) → `docs/context/worker-reads-stale-content-facade.md`
- Worker CPU pegged and "nothing alerted", or assuming a `severity=page` alert woke someone (CloudWatch twin did fire; `page` routes only to Discord) → `docs/context/worker-oom-regex-backtrack-2026-10-03.md`
- Measuring CRDT doc bloat, or reading the engram-crdt dashboard (the checkpoint flatten was removed in 0.60.1 because it doubles bodies; never reintroduce a server reset) → `docs/context/crdt-bloat-measurement-traps.md`
- The CRDT bloat alert fires on a small note, or reading `notes.version` as an edit count (it counts debounced checkpoints, Trap 0; 64 KB floor + save-rate gauges, #2175) → `docs/context/crdt-bloat-measurement-traps.md`
- Compacting a bloated CRDT doc, a `gen` / `lineage_stale` / `crdt_rebase` frame, `notes.crdt_generation`, or `crdt_lineage_archive` (the lineage generation fence; never merge two lineages) → `docs/context/crdt-lineage-generation.md`
- A note's CRDT state holds hundreds of client ids, or server writes add a client id per save, or `server_clock_total` (`regressed`, `behind_tail`) is non-zero (client-id accretion, `CrdtBridge.server_client_id/1`) → `docs/context/crdt-bloat-measurement-traps.md`
- `engram-prod-crdt-save-loop` fires, or an unchanged re-push (`POST /api/notes`, same body) still bumps `notes.version` (server-normalised CRLF/frontmatter never hash-matched, Trap 0b), or a Cloudflare block on a Tempo/PostHog `client.address` matches nothing (it is /24-truncated; get the real IP from CF GraphQL) → `docs/context/crdt-bloat-measurement-traps.md`
- Note content doubled or interleaved, or the server holds a note TWICE, or disk holds it twice while the server holds it once (one-encoder invariant, frontmatter re-seed, flatten boundary #958, create-race text-match `:stored`) → `docs/context/crdt-lineage-doubling.md`
- A `.canvas` is empty in Obsidian but full on the server / via MCP, or you are adding a REST/MCP write for a non-markdown file type (REST seeds Y.Text, the plugin reads canvas only from the structural Y.Maps; a later local edit pushes the empty canvas) → `docs/context/rest-canvas-empty-on-device.md`
- A note renamed from `.canvas` to `.md` or back shows old, blank or doubled text, a deleted card returns, or you read a canvas doc's `content` text (`engram_retyped`, `convert_doc`, `board_text`) → `docs/context/rest-canvas-empty-on-device.md`
- A note has CRLF, mixed line endings, a lone `\r`, or you are touching a note ingest point → `docs/context/line-ending-policy.md`
- Note version history, the outbox write path, adding a content-write path or an MCP write tool → `docs/context/note-revisions-history.md`
- Every `crdt_create` returns `create_failed` on a NEW vault, or a create leg drops a re-minted note id → `docs/context/crdt-create-cross-vault-id-reuse.md`
- `Repo.with_tenant/2` funs return bare values (or use `with_tenant!/2`), never `{:ok, _}` → `docs/context/with-tenant-return-wrapping.md`
- `y-indexeddb` `whenSynced` never resolves after `destroy()` → `docs/context/y-indexeddb-whensynced-destroy-hang.md`

**Indexing & Search**
- Asking who is spending Voyage tokens (Prometheus by tier, model, trigger), or the chunk reuse ratio → `docs/context/embed-cost-metrics.md`
- Touching `payload_version`, `PayloadV6`, `ReconcileNotePayloads` or the vector point payload (the folder-row-id design is superseded; read the top banners first) → `docs/context/payload-v6.md`
- Oban indexing pipeline: dedup/debounce, embed on settle (keyword pass per save, dense after 5 min quiet / 30 min ceiling), retry, re-indexing → `docs/context/async-indexing-pipeline.md`
- Adding an Oban worker or cron, or code that marks rows for later processing (queue it when due; the queue throttles, crons are backstops; no two crons share a minute) → `docs/context/oban-scheduling-model.md`
- Stranded Qdrant points after a rename → delete race → `docs/context/qdrant-orphan-points-rename-delete-race.md`
- `DELETE /api/me` slow or 410 on retry, adding Qdrant work to a request path, or `test_62 test_member_delete_blocks_future_login` red on every branch at once (shared CI Qdrant stalled; e2e retry policy is `e2e/helpers/http_retry.py`) → `docs/context/account-delete-off-qdrant.md`
- Qdrant `op=set_payload` p95 jumped from ~10ms to seconds on workers, or a payload write path needs a latency split (use Qdrant's own `rest_responses_duration_seconds` by method; PUT vs POST on `/points/payload`; cause unproven) → `docs/context/qdrant-payload-put-slowdown-2026-10-26.md`
- What a search answers and how long it waits when Qdrant is down or hanging, prod Qdrant search p99 jumps to ~4 s in bursts while CPU is idle, or Qdrant telemetry shows 500s not seen in app metrics (cause unverified) (November 2026 spikes: queueing in the 4-thread search pool, mostly fixed since; p99 is capped by the 4 s search timeout) → `docs/context/qdrant-search-spike-queueing.md`
- Qdrant CPU pegged on a low request rate, `POST /points/payload` p99 in seconds, or adding a payload key to chunk points (per-edit note metadata like fallback `up` rewrites EVERY chunk on every edit; `rest_responses_max_duration_seconds` is a since-restart max, use the histogram) → `docs/context/qdrant-payload-rewrite-churn.md`
- A Qdrant points/RAM/disk panel jumps at a deploy or reads ~3x the real collection (`engram_prom_ex_qdrant_*` gauges are scraped once per ECS task; use `max by`, never `sum`) → `docs/context/grafana-qdrant-metrics-per-task.md`
- Qdrant payload indexes missing or rejected under strict mode (`ensure_collection/2` reconciles them on every boot) → `docs/context/qdrant-payload-indexes-strict-mode.md`
- A Qdrant scroll/search/filter 400s on every retry (prod strict mode refuses unindexed payload keys; `ReconcileNotePayloads` v5 key `u`, #2138; build filters via `Qdrant.match_filter(:user, ...)`, index a key before any reader uses it) → `docs/context/qdrant-strict-mode-unindexed-filter.md`
- (sparse-index cause gone from prod since 2026-12-31, pacing rules kept) Bulk-copying or re-ingesting into a small Qdrant node (mx1 0.5 vCPU / 4 GiB) OOMs or trips strict-mode backpressure, or a collection sits grey with RAM flat and never drains → `docs/context/qdrant-small-node-ingest-oom.md`
- Qdrant disk or memory: how big prod is now, `engram_prom_ex_qdrant_disk_bytes` reads about 2x the real disk use (file lengths, not blocks), when the disk and memory alerts fire, or sizing a chunker/embedding change (`GET /collections/<c>/memory`) → `docs/context/qdrant-disk-breakdown-2026-11-24.md`
- (done on prod 2026-12-31) Moving search vectors from 16-bit to 4-bit (`dense4_512`, `turbo4`, the `dense4_*` flags, `FillDense4`), choosing which dense vector is written or searched (`DenseVectors`), reading the 4-bit vs 16-bit compare on live searches (`dense4_shadow`, `Dense4Shadow`, PromQL) or on stored points of large accounts (`dense4_check`, `CheckDense4`), or deleting the 16-bit one (`dense_vector_drop`, irreversible) → `docs/context/qdrant-4bit-vectors.md`
- (done on prod 2026-12-24) Stopping keyword (sparse) writes to Qdrant (`keyword_sparse_write`, `sparse_written?/0`), dropping the stored `keyword` vector to free disk (irreversible, disk returns during the call, no segment rewrite), or a collection without it at boot → `docs/context/qdrant-keyword-vector-drop.md`
- Qdrant points that hold no vector (`empty_point_*` flags, `chunk_points.no_point`, `PurgeEmptyPoints`), fewer Qdrant points than `chunk_points` rows, or `OrphanSweep` calling a point missing on purpose lost (the `points-drop` alert during the purge) → `docs/context/qdrant-empty-points.md`
- Restoring a deleted note re-embeds it or charges the allowance, keeping a trashed note's vectors for a while (`trashed_vectors_keep_hours`, `TrashedVectors`, `PurgeTrashedVectors`), or a trashed note that still has `chunk_points` rows → `docs/context/trashed-vectors-wait.md`
- Search probes or a before/after search baseline return different results with no code or vault change (keyword leg IDF is per COLLECTION, so any other account's writes shift your ranking; deleting them does not undo it; CI uses its own collections) → `docs/context/search-baseline-drift-collection-idf.md`
- Touching the kwsearch writer or its feed read (`native/kwsearch`): an unaliased `xid::text` sorts the feed as TEXT and skips rows, background Tantivy merges resurrect deletes, clearing all note markers applies stale passes, "drained" means the applied cursor, not lag_s, the daily repair pushes the same notes every day (`keyword_reconcile_unmatched_total`), a lost gen 2 feed write must leave no gen 2 row in its transaction → `docs/context/kwsearch-writer-traps.md`
- Deploying or sizing the kwsearch host, or building its staging image in CI (arm64 systemd binary from S3, RDS CA bundle for the feed reader, `KW_WRITER_THREADS`/`KW_WRITER_HEAP_MB` memory knobs, backend `KWSEARCH_CA_PEM`), or how it stops on SIGTERM and what a kill mid-commit costs → `docs/context/kwsearch-host.md`
- Reading the kwsearch vs sparse keyword shadow compare (overlap, top-k, Jaccard, top-1, "is Tantivy better" from opened-note ranks, PromQL, plugin/multi-node blind spots, `Shadow.Opens` in-memory records) → `docs/context/keyword-shadow-quality.md`
- Running voyage-4-nano in Ollama for staging/dev (official GGUF only, purpose prompts, NFC, dims, num_ctx, per-plan env, why self-host default stays nomic 768) → `docs/context/voyage-4-nano-ollama.md`
- An edit re-embeds far more chunks than it changed, or you are about to change how `split_text/2` packs chunks (boundaries cascade to the end of the heading section; paragraph-granularity looks like a free fix and is not) → `docs/context/chunk-boundary-stability.md`
- Measuring chunk reuse (repeated synthetic paragraphs + `MapSet` gives a wrong answer — match with multiplicity) → `docs/context/chunk-boundary-stability.md`
- Language detection (lingua-rs in engram_native) memory: `low_accuracy_mode` dial, the #891 OOM crash-loop → `docs/context/lingua-language-detection-memory.md`

**Billing & Pricing**
- Slow or refused `POST /api/attachments` (402/413/415), ALB p95 alarm with flat CPU, or a parser 413 missing from route metrics and logs → `docs/context/attachment-upload-refusal-chain.md`
- Paddle MoR integration, webhook signature, event lifecycle, `custom_data`, affiliate flow, list pagination (stop on `has_more`, never `next`) → `docs/context/paddle-integration.md`
- Checking our Paddle integration against Paddle's docs, or "are we doing what Paddle recommends?" (webhook retry/ordering, checkout success signal, wallets, invoices, per_page max 30; gap table with owners) → `docs/context/paddle-conformance-audit.md`
- `tier` values contract (default `free`, gate on `!active`) → `docs/context/billing-tier-frontend-contract.md`
- Apple Pay / Google Pay checkout stuck at Paddle `action_required` with no error, or adding a timer/close/redirect on a Paddle checkout event (never arm one on `PAYMENT_INITIATED`) → `docs/context/paddle-wallet-checkout-closed-mid-sheet.md`
- Attachment executable blocklist (was the MIME whitelist, Pricing v2 §H), or a 422 `note_path` refusal (`.md`/`.canvas` as an attachment) → `docs/context/attachment-mime-whitelist.md`
- Old (format 1) attachments that still download through the server, `attachment_reseal*` flags, `attachment_reseals` rows, or putting a re-sealed file back → `docs/context/attachment-reseal.md`
- Attachments over the 11 MB request ceiling, resumable `/api/attachment-uploads` parts protocol, content format v2, rotation gate on attachment writes → `docs/context/attachment-chunked-upload.md`
- Self-host silently drops attachments, or you are renaming/adding a boolean plan-limit key (`true` must always mean GRANTED) → `docs/context/self-host-capability-polarity.md`
- Changing a request shape an older plugin still sends, or raising the plugin version floor (mark the old path `compat(plugin)`, delete shims at the floor) → `docs/context/plugin-compat-shims.md`

**Auth, OAuth & MCP**
- Publishing a Terms or Privacy version (`@version_meta`, `effective_date`, `material`; changing either re-emails everyone), or how users are notified → `docs/context/legal-change-notices.md`
- Self-host first-run admin claim, the setup token printed at boot, `ENGRAM_SETUP_TOKEN` for CI/e2e/dev, or a fresh instance refusing signup with `setup_token_required` → `docs/context/self-host-setup-token.md`
- Gating a Phoenix **channel** on onboarding/billing, or a paywalled account is syncing anyway (`RequireOnboarding` is a Plug and never runs on a socket; `user:` must stay UNGATED) → `docs/context/onboarding-gate-is-http-only.md`
- A test asserting paywall/tier/onboarding behavior passes but shouldn't (`config/runtime.exs` clobbers `billing_enabled` to false for the whole suite) → `docs/context/onboarding-gate-is-http-only.md`
- OAuth 2.1 + DCR on `/api/mcp` — wire flow, endpoints, token model, scopes → `docs/context/mcp-oauth.md`
- An `oauth_refresh_reuse` line or a killed OAuth grant: lost reply, two processes or a stolen copy (`successor`, `ip_matched`, `used_seconds_ago`) → `docs/context/mcp-oauth.md`
- Codex MCP connections die and retry a dead refresh token forever, or the OAuth refresh-loop alert fires on one family kill (Codex <= 0.163 race; alert on families killed, not rejections) → `docs/context/mcp-oauth.md`
- OAuth discovery advertises a `:80` port, or an MCP client can't reach the auth server behind edge-terminated TLS → `docs/context/oauth-discovery-urls-behind-edge-tls.md`
- What the MCP conformance suite does and does not prove (green means a lenient client coped; CIMD coverage is one vendor's document; OAuth stage runs on staging only) → `docs/context/mcp-conformance-suite-limits.md`
- CIMD documents are negotiated, DCR registrations are policed, don't share the changeset (the 2026-08-04 outage: every Claude connect died on `invalid_client`) → `docs/context/cimd-vs-dcr-validation-policy.md`
- `mcp-connector-refused` fires daily / a CIMD client host is dead / sweep says `unchanged` for a failed refetch / `oauth-rate-limited` from a shared network (one failed refetch writes 2 matching lines (4 total); 60m window) → `docs/context/cimd-sweep-and-connector-alert-noise.md`
- A user who signed up INSIDE an MCP client's OAuth flow gets valid tokens and then 403 `onboarding_required` on every tool call forever (nothing in the grant path runs or links onboarding; `device_auth_controller.ex:21` is the existing precedent for relaxing it) → `docs/context/mcp-first-signup-onboarding-deadend.md`
- Auditing prod for users who never onboarded (`engram_audit_ro` is RLS-bound — a correlated subquery over `users` returns 0 for every row, silently; prod Loki ships warn+ only, so successful 2xx traffic is invisible) → `docs/context/mcp-first-signup-onboarding-deadend.md`
- Publishing to the official MCP registry (`server.json`, `mcp-publisher`, GitHub namespace auth), a personal `mcp-publisher login github` 403s on the org namespace (publish runs via OIDC on each release tag), or changing the listing title/description → `docs/context/mcp-registry-publishing.md`
- A third-party MCP directory (Smithery, MCPRush) scan or gateway 403s on `mcp.engram.page` (it is `McpOriginGuard` rejecting the gateway's Origin, NOT Cloudflare Bot Fight Mode), or serving the SEP-1649 server card → `docs/context/mcp-directory-listing-and-gateway-origins.md`
- Submitting or updating the ChatGPT plugin directory listing (ZIP from `openai-plugin/`, never "Upload new", domain-challenge route, reviewer login via Clerk `bypass_client_trust`) → `docs/context/openai-plugin-directory-submission.md`
- Changing an MCP tool definition, or the TDQS lint job is red (regenerate `mcp-tools.json`; model-graded scoring is a hosted post-release report, not a CI job) → `docs/context/mcp-tdqs-baseline.md`
- Refresh-token rotation — leeway/overlap window, token-family reuse detection → `docs/context/refresh-token-reuse-detection.md`
- How `/settings/connections` + the onboarding checklist identify an OAuth/MCP client (slug attribution, the three hosting classes, HTTPS trust model) → `docs/context/connections-client-identity.md`

**Frontend / SPA**
- Lighthouse reports bad CLS or signs you out on dev, `bun patch` not picked up by Vite, an i18n string ships untranslated, or a CM6 `HighlightStyle` never matches → `docs/context/webapp-frontend-dev-gotchas-lighthouse-patches-i18n.md`
- Frontend SPA map — bootstrap chain, runtime router, api/sync/realtime layer, viewer/editor (start here for web-app work) → `docs/context/frontend-architecture.md`
- Form controls and buttons: the one control height (`--spacing-control`), `<Input>` vs raw `<input>`, button role -> variant/size, the `<Button>` className rule → `docs/context/form-controls.md`
- Adding/editing a UI string, adding a language, or a bad translation (translategemma pipeline, diff-only CI bot, model-free gates) → `docs/context/webapp-i18n.md`
- Spot-checking the twelve web-app translations in a browser (language switch and auto-detect, surface checklist, per-locale native-speaker review list, known gaps) → `docs/context/webapp-i18n-spot-check.md`
- Wikilink (`[[...]]`) → note resolution in the SPA viewer → `docs/context/spa-wikilink-resolution.md`
- Footnotes in the CM6 editor: build vs adopt → `docs/context/codemirror-footnote-options.md`
- Matching Obsidian's real Properties panel CSS/geometry → `docs/context/obsidian-properties-parity.md`
- A Radix menu item that opens an inline editor (use `modal={false}`, or the blur-committing input fights the menu) → `docs/context/radix-modal-menu-vs-blur-committing-input.md`
- An e2e locator or screen reader stopped seeing a string after you swapped text for an input/icon → `docs/context/text-to-control-breaks-locators-and-a11y.md`
- Who is using Engram: activity events, the PostHog surfaces, real DAU → `docs/context/product-activity-analytics.md`
- Customer insights: our own event log (`analytics_events`), daily snapshots, the operator role and `/api/operator/insights` reports → `docs/context/customer-insights.md`
- Touching `frontend/src/analytics/`, the `/ph` proxy, or bumping `posthog-js` (SDK-added `$current_url` leaks vault slugs; `sanitize_properties` is deprecated and fails open) → `docs/context/posthog-instrumentation-traps.md`
- Web app 404s every vault-scoped call (folders/attachments/notes), or a client-only fixture id poisoned persisted `activeVaultId` → `docs/context/stale-active-vault-404s.md`
- `window.__ENGRAM_CONFIG__` first-paint state injection pattern → `docs/context/spa-state-injection.md`
- Login boot perf (PR #842) — chunk-size measurement, VLQ-decode under hidden sourcemaps → `docs/context/frontend-login-boot-perf.md`
- Lighthouse CLS fails the release gate on some runs and scores 0.000 on others (empty-opened Y.Doc paints the editor, properties land above it; read LayoutShift rects from the trace before theorizing) → `docs/context/lighthouse-cls-empty-doc-open.md`
- Folder-tree `rebuildTree()` triggers, optimistic move/delete/duplicate → `docs/context/folder-tree-optimistic-rebuild.md`
- The sidebar tree flashes empty every few minutes, or you are writing query options a caller reads via `getQueryData`/`fetchQuery` (no observer → `gcTime` deletes the entry, and `invalidateQueries` won't refetch it) → `docs/context/folder-tree-optimistic-rebuild.md`
- Adding a cache that holds note/folder data, or wondering why a sidebar view has no key of its own (one `['vault-tree']` query, everything else is a `select` view of it) → `docs/context/folder-tree-optimistic-rebuild.md`
- History of marker vs derived folders (#1472, a web folder delete reverting; finished: folders are rows now, archived) → `docs/context/archive/derived-vs-marker-folders.md`
- Adding a `?flag=true` query param to a controller (nothing casts query params here; `type: :boolean` in the OpenAPI op silently no-ops `?flag=1`) → `docs/context/archive/derived-vs-marker-folders.md` (Gotchas)
- Mobile keyboard toolbar — why it hides on some phones, the decoy Yjs UndoManager, caret-after-insert → `docs/context/mobile-editor-toolbar.md`
- Writing a CM6 live-preview decoration (lezer reads `[!type]` as a Link; one highlight tag serves many nodes; `syntaxTree` is lazy) → `docs/context/codemirror-live-preview-extensions.md`
- A route guard or view acts on state that mutations definitely updated (user bounced back to a completed onboarding/wizard step; loop only a full page reload escapes) → `docs/context/bootstrap-seed-cache-dual-authority.md`
- A mutation's caller navigates to a page that reads `gate_ok` (MCP-first signup lands on `/` instead of consent Approve; `invalidateQueries(["onboarding","status"])` must be AWAITED) → `docs/context/onboarding-status-refetch-race.md`
- Adding a shadcn/Base UI component (popup untappable inside a Radix sheet on mobile, field unnamed while the list is open, SPA-wide 504 `Outdated Optimize Dep` after a `bun remove`, `fireEvent.click` won't open a combobox) → `docs/context/shadcn-combobox-adoption.md`
- Moving web-app or plugin logic into Rust/WASM (which candidates win, which lose, and the build pattern), or the web app's engram_core wasm module (`native/engram_wasm`, rebuild) → `docs/context/frontend-wasm-candidate-audit.md`

**Issue tracker**
- An old issue's description contradicts the code, or you are triaging a stale backlog (`Refs #N` drift + the detection recipe) → `docs/context/backlog-refs-drift.md`

**Testing & CI**
- Unit tests hit a 60 s timeout inside `code_server`, `redefining module ...Bucket_N` warnings, or adding a PromEx histogram → `docs/context/promex-runtime-bucket-code-server-stall.md`
- Full test strategy, ExUnit tooling, CI pipeline, local gate loop before pushing, "a test must be able to fail" rules, quality lints (credo/sobelow/dialyzer) → `docs/context/testing-strategy.md`
- CI pipeline & gating — what runs vs what gates, post testing-architecture migration → `docs/context/ci-pipeline-gating.md`
- Merge queue: PR ejected from the queue, `merge_group` run missing or stalled, what runs on `gh-readonly-queue/*` → `docs/context/ci-pipeline-gating.md`
- `ci` went green while an e2e suite was still running, or a test is red on a PR but main merged green (main fingerprint-skips every test job after a merge; only the 06:00 nightly re-runs all) → `docs/context/ci-pipeline-gating.md`
- Running the ExUnit suite locally against Docker Postgres → `docs/context/local-backend-testing.md`
- `Vault not registered after 15s` E2E diagnostic ladder — don't just bump the timeout → `docs/context/e2e-vault-registration-diagnostics.md`
- `Application.put_env` in `async: true` tests is a flake source (fix the mutator, or route the read through `Engram.ServiceConfig` per-process overrides) → `docs/context/exunit-application-env-races.md`
- A test that commits fixtures (`Sandbox.unboxed_run`) or asserts a plan or scan count, or a test that goes red only in one CI partition (leaked Oban jobs; a cached plan can ignore `SET LOCAL enable_seqscan`, so `DISCARD PLANS` first) → `docs/context/testing-strategy.md`
- Writing a test that proves a query is tenant-scoped (only INSERT raises; the suite connects as a SUPERUSER; use `Engram.RlsCase` + a zero-rows CONTROL test) → `docs/context/rls-enforcement-testing-traps.md`
- A DataMigration or backfill passes the unit suite but raises on staging/prod (fleet-only maintenance-pool branch never runs in tests; `subquery` with `select: 1`; adding a new DataMigration needs `maintenance_pool_registry_test`) → `docs/context/fleet-path-only-data-migration-bugs.md`
- An e2e assertion counts something vault-wide, or a test's failure count refuses to move across product fixes (the e2e vault is session-scoped and shared by ~110 tests) → `docs/context/e2e-session-vault-scoping-trap.md`
- Several unrelated `e2e-crdt` tests fail in one run (live-binding + seq-gap-heal + orphaned-claim + web-to-obsidian): check whether both Obsidian instances died mid-run before counting N bugs → `docs/context/e2e-simultaneous-failures-obsidian-death.md`
- A CDP call starts returning `[Errno 111] Connection refused`, or a "content never propagated" 120s timeout while the backend log stays healthy: read `obsidian-stderr-*.log` / `host-forensics.log` for the OOM kill → `docs/context/e2e-simultaneous-failures-obsidian-death.md`
- Every Obsidian of one e2e job dies in the same second (`Xvfb ... rc=-9`, `X connection error received`), or you are changing how e2e picks Xvfb displays or kills Xvfb (two jobs shared a run-number window; claim an flock window, kill only recorded pids) → `docs/context/e2e-display-window-collision.md`
- Deciding whether a red e2e run is a real regression (same test passing on the SAME sha in a sibling run; check the pinned PLUGIN sha too) → `docs/context/e2e-simultaneous-failures-obsidian-death.md`
- Why `prebuild-mix` recompiled everything despite cache hits (absolute-path compile manifest) → `docs/context/ci-mix-compile-cache-runner-path.md`
- Bun lifecycle-script trust model, `trustedDependencies`, the pngquant CI flake (#975) → `docs/context/bun-postinstall-trust.md`
- Red `e2e-clerk`: which failures are REAL bugs vs load vs a lying oracle → `docs/context/e2e-clerk-failure-taxonomy.md`
- All e2e modal tests fail "Modal option not found" (stranded sync-preview modal cascade) → `docs/context/e2e-sync-preview-modal-cascade.md`
- Playwright clicks hang / headless Chromium renders no frames on the dev box → `docs/context/headless-chromium-no-raf-playwright.md`
- Changing the headless CRDT test tier, or `main.ts`'s CRDT lifecycle (the headless harness must mirror it) → `docs/context/headless-harness-mirrors-main-ts.md`
- Testing-architecture migration record: report-only e2e, the flake ledger, why the gate is deterministic → `docs/context/testing-architecture-migration.md`
- The e2e harness is an API consumer. Before changing any endpoint contract (caps, status codes, param semantics), grep `e2e/` and `frontend/e2e/`, not just `frontend/src` and the plugin. A 500-id 422 cap on batch-delete once broke e2e teardowns that send 1000+ ids. Remaining caps: notes `batch_upsert` 500 (encrypt + CRDT merge per entry), attachments `batch_delete` 500.
- Adding a fast mode to a fingerprinted CI job, widening a cache restore-key, or a job reads a file in no fingerprint group → `docs/context/ci-fingerprint-markers.md`
- CI registry `:5001` refused or `manifest unknown` after a prune, or changing CI registry retention/GC (marker window < image window, never GC near a push) → `docs/context/ci-registry-down-during-appdata-backup.md`
- A `Post <name>` cache step takes 10-15 min, or adding a cache / image-push target in CI (runs-on/cache only; NO_PROXY for push hosts) → `docs/context/github-cache-upload-cliff.md`
- "Checkout plugin" slow/hung, CI Postgres unhealthy on `gamingpc-*`, Clerk 429 in e2e-browser, lychee sentry.io refused, a job with a step stuck `in_progress` and no log, or infra `assert-main-tip` red (credentialed git URLs bypass git_cdn; tmpfs every CI Postgres) → `docs/context/ci-runner-network-and-disk-gotchas.md`
- unit-tests SIGKILLed (exit 137) on several `gamingpc-*` jobs at once, or ExUnit 60 s timeouts in insert-heavy tests on `runner-*` (too many `heavy` runners per VM; Postgres is already tmpfs) → `docs/context/ci-runner-network-and-disk-gotchas.md`
- A CI step reads a file another job overwrote: JSONDecodeError at char 0, empty or truncated output on a self-hosted runner (runners on one host share /tmp; use $RUNNER_TEMP) → `docs/context/ci-runner-network-and-disk-gotchas.md`
- Clerk test users piling up on staging or CI, picking an email for an ad-hoc staging account (`+clerk_test@`), or a cleanup job is green but the instance still leaks (wrong key, or a missing secret that `exit 0` skips) → `docs/context/clerk-test-user-reapers.md`
- Touching sobelow or `.sobelow-skips`, or regenerating skips after a line shift (fingerprints defend locations not provenance; `rm` before `--mark-skip-all`) → `docs/context/sobelow-silent-no-op-and-fingerprint-skips.md`

**Deploy & Infra**
- Release image is amd64+arm64: how `image-arm64` / `mirror-image-to-ecr` build the index, an arm-only CI failure, a NIF that will not load on arm64, rolling prod back to a pre-multi-arch image → `docs/context/multiarch-release-image.md`
- Looking for client logs on SaaS (Loki vs the `client_logs` table, `client_logs_stop_writes`, LogQL replacements) → `docs/context/client-logs-loki-only-on-saas.md`
- `oban_jobs` index bloat, the daily `Oban.Reindexer`, a manual `REINDEX CONCURRENTLY`, leftover invalid `_ccnew` indexes, or the owner-login one-off `index-window` (`Engram.Release.IndexWindow`, `OwnerOneoff`) → `docs/context/oban-jobs-reindex.md`
- Every boot crash-loops on `checked out the connection for longer than 15000ms` with no slow query, writing a data migration that loops over users (checkout timeout, RLS pre-check, never log-and-continue, real boot budget), a group on one shared network gets 429s, testing a per-minute limiter, or a planned patch release shipped as a minor (any `feat:` commit) → `docs/context/boot-migration-and-shared-ip-limits.md`
- AWS ECS deploy, backups, observability, security checklist → `docs/context/deploy-prod.md`
- Shipping a change an older release cannot read, rolling prod back below a release, raising the rollback floor, or `release-floor-gate` / engram-infra `engram-rollback-floor` is red (`priv/release_floor`, `Engram.Release.Floor`, `[allow-below-floor]`) → `docs/context/rollback-floor.md`
- `git push` of a `release-v*` tag is rejected as `already exists` (release-please cuts the tag itself on release-PR merge), or `deploy-prod.yml` / `terraform apply` is green and you are about to call prod deployed (neither waits for the ECS rollout), or verifying a rollout/WORKER tier without AWS credentials, or Loki's newest line stopped after a deploy → `docs/context/deploy-prod.md`
- Checking whether a frontend change shipped by grepping the deployed SPA, or a `version` field that won't move after a deploy (the entry bundle proves nothing — routes are lazy chunks; trust `build_sha`) → `docs/context/frontend-ship-verification-bundle-grep.md`
- Expecting a main merge to move prod frontend traffic (`deploy-frontend` only uploads a zero-traffic version; only `frontend-promote.yml` shifts traffic) → `docs/context/frontend-ship-verification-bundle-grep.md`
- Baseline DR runbook: RDS snapshots, S3 versioning, Qdrant backups, rebuilding a lost Qdrant collection (not with SQL; `dense4_create` first) → `docs/context/disaster-recovery.md`
- An attachment's stored file was deleted or overwritten, or reads answer 410 `blob_missing`: `ReconcileAttachmentBlobs`, rechecks of a row pinned to an old version or given up as `s3_missing`, `current attachment version does not hold its row's bytes`, restoring an S3 version by hand, the staging restore drill (`direct_s3_staging.sh -k test_g`) → `docs/context/disaster-recovery.md`
- Why `_build` cache mount across Docker RUN steps ships stale beams → `docs/context/docker-build-cache-pitfalls.md`
- Local dev loop, hot reload, IEx tricks → `docs/context/dev-iteration-loop.md`
- Local Qdrant dies mid-upsert with `Req.TransportError: socket closed` while `docker inspect` still says healthy (SIGILL, not OOM — this host has no AVX2; read `RestartCount`, not `oom`) → `docs/context/local-qdrant-sigill-no-avx2.md`
- PG18/UUIDv7 prod crash-loop root cause — in-place engine bump vs specced taint+recreate; `verify_schema_baseline/0` guard → `docs/context/pg18-uuidv7-prod-crashloop-2026-06-11.md`
- A test fails or passes strangely on one branch right after another branch changed the Rust NIF (shared CARGO_TARGET_DIR loads the other branch's .so) → `docs/context/native-nifs.md`
- One `�` (U+FFFD) in a note whose stored text has an emoji, or two contradicting text copies (`body_repair`, yrs 0.25 emoji cut, Engram#3395) → `Engram.Notes.BodyRepair` moduledoc, runbook in `docs/context/service-flags.md`
- Deriving note text from `crdt_ct` instead of `content_ct` (store body once, `crdt_text`, `CrdtText.derive/3`, `BodyDriftAudit`) → `docs/context/native-nifs.md` "Note text from the CRDT state"; running the full body audit in prod (`body_drift_audit` flag) or emptying old stored copies (`body_stamp_backfill`) → `docs/context/service-flags.md`
- Changing how a note's title or chunks are parsed (`note_title`, `chunk`, `{:derive, fallback}`, parse once, the title lookahead) → `docs/context/native-nifs.md` "Parse once"
- Encoding or decoding JSON anywhere (`Engram.Json`, Phoenix `:json_library`, Req `json:`), or its output differs from Jason → `docs/context/native-nifs.md` "All JSON"
- A JSON reply carrying note bodies (MCP tool results, REST note reads) is slow or grows process heap, or Jason escape shows in a profile (`json_string`, `Engram.JsonStrings`) → `docs/context/native-nifs.md` "JSON string escape"
- Adding a path that takes Yjs bytes from a client (channel frame, upload, state vector), or bumping yrs/y_ex (the bounds walk must match the decoder) → `docs/context/native-nifs.md` "Client Yjs bytes"
- `mjml` vs `lingua` rustler_precompiled version conflict — pin override → `docs/context/rustler-precompiled-nif-conflict.md`
- Worktree compile fails on a dep module "not available" (`expo_po_parser`, `Hammer`); `mix deps.compile X` without `--force` silently no-ops; hardlinked `deps/` can omit yecc/leex-generated beams → `docs/context/worktree-deps-artifact-staleness.md`
- `git push` from a worktree hangs or is rejected at the pre-push gates, `mix` reports `erts-14`/OTP 26, or `:opentelemetry` fails with `missing_module,opentelemetry_sup` (bare push runs the gates on the system OTP; always `mise exec -- git push`) → `docs/context/worktree-push-otp-mismatch-rebar-dep.md`
- ExAws KMS traps (key-first args, manual base64, scope creds to `:ex_aws, :kms` or S3 auth silently breaks), plus the Tier-4 / Phase F provider-routing roadmap → `docs/context/aws-kms-provider-integration.md`

**Encryption**
- Runbooks: per-user DEK rotation (T3.7) + half-state recovery, master-key rotation (staging/self-host only; prod is KMS) → `docs/context/encryption-operations.md`. The content-hash HMAC backfill was removed 2026-10-06 (prod at zero; see "Pruned" in `docs/context/data-migrations-ledger.md`)
- Invalid UTF-8 at rest (bytea bypasses PG validation) → `Jason.encode` 500 at every JSON egress; fix + backfill task → `docs/context/invalid-utf8-at-rest-json-500.md`

**Perf & Quality**
- A query budget test fails, adding an `Engram.Cache` entry, or changing what runs inside `with_tenant` / `after_commit` on a hot path → `docs/context/request-query-budget.md`
- A plan test passes but staging reads the whole vault, an expression index unused under RLS, or a predicate applying `||`/`uuid_send`/a cast to a column (non-leakproof quals cannot drive an index under FORCE RLS; superuser plan tests hide it; test with `QueryPlan.rls_plans/3` as `engram_app`) → `docs/context/rls-leakproof-index-quals.md`
- Adding `prepare: :named` to a query, a keyed `notes` lookup reading a vault-led index, or a union whose planning outweighs its execution (generic plans pick `notes_user_vault_live` at 40 tenants; the link-target union stays unnamed; prune empty parts instead) → `docs/context/notes-generic-plan-mis-pick.md`
- A folder walk probe reads every sibling (`folders_live_parent_id`/`folders_parent` with `name_hmac` a Filter), or two indexes share leading keys and the wrong one wins on height → `docs/context/notes-generic-plan-mis-pick.md` (fourth and fifth instances; the fifth is an unvacuumed table where parent-only indexes tie)
- Writing a `notes` lookup by id that also checks `user_id`/`vault_id`, or one that reads a whole vault during a first sync → `docs/context/notes-generic-plan-mis-pick.md` (sixth instance: compose from `Notes.scoped_live_id/3`)
- A whole-vault count or GROUP BY on `notes` is slow only when cold, or `list_folder` hits the 5 s statement timeout → `docs/context/notes-generic-plan-mis-pick.md` (seventh instance: order the subquery as the covering index)
- A batch lookup by path is slow or 503s only in a vault with a moved folder (`hash-match`, one `OR` arm per path) → `docs/context/notes-generic-plan-mis-pick.md` (one arm per path)
- A plan test ignores an index the test itself created (`CREATE INDEX` in a sandbox, `keyed_paths!/0`), on some runners only → `docs/context/notes-generic-plan-mis-pick.md` (last section: `pg_index.indcheckxmin`)
- Prod RDS SwapUsage alert while RAM looks fine, finding which job/query loaded the DB (RDSOSMetrics processList, slow log, PI group names), or adding a cron/maintenance job (no O(table) scans, no index on a save-written column, `cron_scan_bound_test`) → `docs/context/maintenance-job-db-load.md`
- Read-path decrypt perf — parallel_map economics, when it helps vs hurts → `docs/context/read-path-decrypt-perf.md`
- Perf caches + invalidation contracts (2026-06-12 audit wave) → `docs/context/perf-caching-invalidation.md`
- Replacing hand-rolled code with a shared helper (consolidating a PARSER silently drops accepted input shapes no test names — CRLF frontmatter read as "no frontmatter"), or a log metadata key built inside a helper that Credo cannot see → `docs/context/consolidation-drops-undocumented-tolerances.md`
- Moving a `Logger` call into a shared helper, or renaming/re-arity-ing a function that logs (prod alerts filter on `metadata_mfa`; the alert silently matches nothing) → `docs/context/consolidation-drops-undocumented-tolerances.md`
- Adding/reading a WebSocket metric, or a socket panel reads No data (`EngramWeb.Telemetry.metrics/0` never reaches Prometheus; Phoenix encodes a broadcast once per serializer; ChannelTest bypasses the serializer) → `docs/context/websocket-metrics.md`
- Who pulls how many bytes, per account reply bytes, egress per user, the `egress_heavy_account` alert, wire vs uncompressed bytes, `EgressMeter.put_body_bytes` for a compressing plug → `docs/context/egress-per-account.md`
- A user stuck on a plugin below the floor (426 retry loop, who is due the update email, `plugin_refusals`, `plugin_update_email`) → `Engram.PluginRefusals` moduledoc, flag in `docs/context/service-flags.md`
- A deleted account coming back empty, or a sign-in answered 401 `account_deleted` (`deleted_clerk_ids`, how long an id stays blocked) → `Engram.Accounts.DeletedIdentities` moduledoc
