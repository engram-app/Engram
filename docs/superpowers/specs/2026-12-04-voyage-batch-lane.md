# Voyage Batch lane for system re-embeds (design spec)

_2026-12-04. Spec only, no production code. Implementation starts after
`fix/recap-requeue-loop` and `feat/embed-on-settle` merge (both touch
`embed_note.ex`). Plan: `docs/superpowers/plans/2026-12-04-voyage-batch-lane.md`._

## 1. Goal and decision record

Goal (Todd, 2026-12-04): every re-embed the user is not waiting on goes through
Voyage's Batch API (33% cheaper, results within 12 h).

**Product decision (Todd, 2026-12-04, relayed by the coordinator session):
first sync must be immediate wherever possible, because that is where users get
sold.** So:

- First sync and every user-initiated bulk add (imports, a new device pushing a
  vault, a restore the user started) stay fully **realtime**. No split, no batch.
- Batch is only for **system-initiated** work the user is not waiting on:
  version/chunker/model rebuilds, reconcile and re-verify repairs, woken
  Free-tier notes, and plan-upgrade re-embeds (the last only because the
  existing vectors keep serving search until the new ones land, section 4).
- Instead of a first-sync split, this spec covers how first sync gets maximum
  realtime throughput without starving other users' live edits (section 6).

## 2. Facts this rests on

| # | Fact | Source |
|---|---|---|
| F1 | Batch: 12 h completion window, 33% off, JSONL uploaded via the Files API, one `custom_id` + `body` per line, results unordered (match by `custom_id`), max 100K inputs per batch, 1,000 inputs per line, model limits per line (voyage-4-large: 32K context, 120K tokens per request), max 100 in-flight batches and 1B tokens per org. Status "Public Preview". | docs.voyageai.com/docs/batch-inference (2026-08-03) |
| F2 | The model and other params go in `request_params` when the batch is created, not per line, so **one batch = one model**. A docs example spells it `requests_params`: check the API reference. | same |
| F3 | Statuses: `validating, failed, in_progress, finalizing, completed, cancelling, cancelled`. There is no `expired` status: unfinished requests at 12 h appear in the **error file** as `error.code = "batch_expired"`, not billed. Per-request 500s also appear as errors. | same |
| F4 | Files: `DELETE /v1/files/{id}` exists; files otherwise live ~30 days (`expires_at`); $0.05/GB-month. Whether deleting the input file affects a running batch is **not verified**. | docs.voyageai.com/reference/delete-file |
| F5 | Free token credits do NOT apply to batch. If the org still has free credits on a model, batch costs more than realtime for that model. Current credit balance: **not verified** (Oct notes: 200M free nearly exhausted). | /docs/pricing (2026-11-25) |
| F6 | The voyage-4 family shares one embedding space ("embeddings generated from different models can be used interchangeably"). Our own eval: lite documents + large queries score pooled NDCG@10 1.036 vs large documents + large queries 1.046 (about 1% lower; ja about 3% lower). | blog.voyageai.com/2026/01/15/voyage-4, docs.voyageai.com/docs/embeddings, workspace `reports/2026-10-19-rechunk-once/multilingual-model-quality.md`, `EmbedModels` moduledoc |
| F7 | Prod Voyage index tokens, last 30 days (Grafana `engram_prom_ex_voyage_embed_tokens_total`, 2026-12-04): edit large 117.6M ($14.11), edit lite 191.0M ($3.82), reconcile large 75.8M ($9.10), reconcile lite 109.6M ($2.19). Rebuild about $0.03, upgrade and retry $0. | Grafana Cloud Prometheus |
| F8 | `trigger=reconcile` today means "ran at backfill priority 9", which is every never-embedded note (`EmbedNote.priority_for/1`: `embed_hash: nil` → 9): first syncs, imports, a person's single new note, woken parked notes and sweep repairs all land there. `feat/first-sync-shaping` adds `lane: :live | :bulk` to tell a person's create from a vault bulk create. | `embed_note.ex:1489-1513`, `feat/first-sync-shaping` |
| F9 | The vector cache (`Indexing.VectorCache`) is keyed `HMAC(content_key, SHA-256(model, dims, dtype, input_type, normalize(text)))`, value encrypted under the user's DEK, 24 h retention, write skipped when the note is gone (FK) or the DEK moved. Every pass looks it up first and sends only misses. | `indexing/vector_cache.ex`, `indexing.ex:2526-2662` |
| F10 | Prod embed throughput knobs: `embed` queue 5 per node, `rebuild` queue 2; client throttle `VOYAGE_RPM` 1600 (index) and `VOYAGE_QUERY_RPM` 400 (search), a cluster-wide Hammer bucket. Requests are packed at most 128 texts / 118,000 bytes (`@embed_batch_size`, `@embed_batch_bytes`). | `config/config.exs:173-183`, engram-infra `main/envs/prod/ecs.tf:601`, `indexing.ex:1985` |
| F11 | Prod scale (2026-12-03): 2,168 users, 209k live notes; the top 40 tenants hold about half the notes; median user has 1-3 notes; chunks per note median 6, p90 28. | workspace `docs/context/prod-db-scale-audit-1m-2026-12-03.md`, `reports/2026-10-18-qdrant-eval/prod-measure.md` |

## 3. Per-trigger lane

One line each: trigger, lane, the user-facing reason.

| Trigger (today's code path) | Lane | Why, as the user sees it |
|---|---|---|
| Typed edit (`EmbedNote`, priority 0, settle debounce from `feat/embed-on-settle`) | realtime | The user is waiting to find what they just wrote. |
| MCP agent write (`embed_settle: :agent`) | realtime | An agent often searches right after writing. |
| A person's single new note (`lane: :live`) | realtime | Same as an edit. |
| First sync, import, new device pushing a vault (`lane: :bulk`) | realtime, packed (section 6) | Todd's decision: first sync is where users get sold. Keyword search is instant either way; semantic must follow within minutes. |
| Retry of a job (`attempt > 1`) | the original job's lane | A retry must not change who waits. (Also fixes the metric caveat that `retry` replaces the trigger.) |
| Poison-cooldown retry (`insert_retry/2`) | realtime, priority 9 | It is a failed realtime job; usually one note. |
| Version/chunker/model rebuild (`RebuildStaleNote`, `Engram.Rebuild` pass) | **batch** | The note keeps its current vectors and stays fully searchable until the new ones commit. |
| Re-verify repair (vectors missing or wrong in Qdrant for unchanged content) | **batch** | Keyword search covers the note meanwhile; nobody triggered it. |
| Reconcile repair of a lost embed event (`embed_hash != content_hash`, no job) | realtime if `notes.updated_at` is within 24 h, else **batch** | A recent change may be an edit the user is waiting on; an old one is not. One column compare, O(1). |
| Woken Free-tier notes (`WakeBudgetParked`, bucket refilled) | **batch** | These notes are keyword-only already; the wake is a system refill, not a user action. |
| Plan upgrade lite → large (`RebuildStaleNote upgrade: true`) | **batch** | The lite vectors keep serving search until the large ones land (section 4). |
| Plan downgrade | none | Large vectors are kept (`EmbedModels.acceptable/1`). Unchanged. |
| Self-host (embedder not Voyage, or billing off) | realtime always | No Voyage, no batch. Ollama has no batch API. |

Lane resolution is a pure function of what the job already carries (worker,
args, priority, `lane`, `upgrade`, `updated_at`): no query, no counter, O(1) per
job. Constant time per edit path holds: an edit never reads batch state.

## 4. Plan upgrade: do the old vectors keep serving?

Yes. The voyage-4 models share one embedding space (F6) and every plan already
queries with voyage-4-large, so a Free user who upgrades keeps searching their
lite vectors with large queries at about 1% lower pooled NDCG@10 (about 3% in
Japanese) until the large vectors land. No second copy of the vectors is needed
and there is no swap step: each note's ingest replaces its lite points with
large ones in the existing `commit_index/2` order (new points first, stale ones
deleted last), so a note is never without vectors. Voyage publishes no numbers
for lite documents with large queries; our own eval above is the evidence.

If a future upgrade crosses embedding spaces (a different model family), that
upgrade is realtime or needs dual vectors; the lane resolver takes the upgrade
to batch only when `EmbedModels.same_space?(from, to)` holds (new one-line
function over a family table).

## 5. Batch lane design

### 5.1 One abstraction: how cache misses get filled

There is no second embedding implementation. Every pass already does: plan
chunks → fingerprint reuse → vector-cache lookup → embed the misses → write the
cache → commit (Qdrant upsert + chunk rows + stamp). The lane only changes the
"embed the misses" step:

- `:inline` (today): misses go to Voyage now, in the pass.
- `:packed` (section 6): misses of many bulk notes go to Voyage together, fill
  the cache, then each note's ordinary pass commits from cache hits.
- `:batch`: misses become batch items. When Voyage returns, ingest writes them
  into the **vector cache**, then re-runs the note's ordinary pass, which finds
  every vector as a cache hit, pays nothing, and commits through the same
  `commit_index/2`, `stamp_embed_hash`, metering hooks and Qdrant upsert.

Consequence: chunk planning, fingerprints, `purpose: :maintenance`, the rebuild
gate and pay-once ledger, budget parks and Qdrant pacing are all reused as they
are. New code is the item table, the Voyage Files/Batches client, and three Oban
workers.

### 5.2 A batch-lane pass

`EmbedNote` / `RebuildStaleNote` run with `embed_lane: :batch` (resolved in
section 3). In `Indexing.embed_dense/3`, when the lane is `:batch` and the
cache lookup has misses, the pass does not call Voyage: it inserts one
`voyage_batch_items` row for the note's misses and returns
`{:error, :embed_batched}`. Like `:embed_continues` today, the reservation it
made stays (those tokens will be paid), nothing commits, and the note keeps its
current index (old vectors, or keyword-only). A note whose misses are zero
commits normally (a pure reuse pass costs nothing and needs no batch).

The replay pass after ingest runs with lane `:batch` too: if text changed since
submission its new misses become a new item (bounded, 5.6), never a surprise
realtime spend. A user edit in the meantime runs its own realtime job, which
supersedes everything (its commit moves `content_hash`; the replay then finds
the note current or embeds only what the edit left).

### 5.3 Item table (`voyage_batch_items`)

One row per note pass; FORCE ROW LEVEL SECURITY on `user_id` like every tenant
table; `note_id` and `user_id` FK `ON DELETE CASCADE`.

| Column | Purpose |
|---|---|
| `id uuid` | Also the JSONL `custom_id` (opaque; no note id, path or HMAC goes to Voyage). One line per item; an item over 128 texts / 118 KB splits into lines `"<id>:<n>"` (reuses `batch_texts/2`, which already sits under 1,000 inputs and 120K tokens). |
| `user_id, note_id` | Tenant and target. |
| `model` | Batch grouping key (F2). |
| `trigger` | For token labels at ingest. |
| `cache_keys bytea[]` | The vector-cache keys, in input order (HMACs, already keyed). |
| `digests_ct, digests_nonce` | The SHA-256 text digests the cache value needs, **encrypted under the user's DEK** (the cache's rule: no unkeyed hash of user text is ever stored). |
| `dek_version` | Ingest drops the item if the user's DEK moved (cache write would be refused anyway). |
| `content_hash` | The note's content at submit, for the "changed since" metric only; correctness comes from the cache keys. |
| `est_tokens, reserved_tokens` | Reservation to release on drop or expiry. |
| `state` | `pending → submitted → ingested \| dropped`, plus `expired` (requeued). |
| `batch_id, attempts, first_queued_at, submitted_at` | Lifecycle, age metric, fallback clock. |

No note text is stored. The JSONL is built in memory at submit by decrypting
the note and re-running planning for the item's note (the text must match the
keys; a key whose text no longer exists in the note is dropped from the line).

Batches table `voyage_batches` (not tenant data): `id, voyage_batch_id, model,
input_file_id, output_file_id, error_file_id, status, item_count, input_count,
submitted_at, completed_at, files_deleted_at`.

### 5.4 Workers (Oban, BEAM-native scheduling)

All on a new `voyage_batch` queue, limit 1 per node (I/O bound, rare).

- **`VoyageBatchSubmit`** (cron every 15 min, plus a `kick` when pending inputs
  pass 20,000): groups `pending` items by model, pages them (keyset by
  `first_queued_at`), builds JSONL per user tenant (`Repo.with_tenant`, DEK
  decrypt), drops (never uploads) an item whose note is trashed or gone or
  whose account is marked deleted, uploads, creates the batch with `request_params` `{model,
  input_type: "document", output_dimension: 1024, output_dtype: "float",
  truncation: false}` (must match the cache key opts), marks items
  `submitted`, schedules a poll. Skips when in-flight batches are at our cap.
- **`VoyageBatchPoll`** (one per batch, unique on `voyage_batch_id`): GET the
  batch; not terminal → reschedule itself (5 min, doubling to 30 min); terminal
  → insert `VoyageBatchIngest`. Deletes the **input file** as soon as the batch
  is terminal.
- **`VoyageBatchIngest`** (one per batch, unique): streams the output file line
  by line (Req `into:` callback; a 20K-input output is about 200 MB of JSON, so
  never `Jason.decode` the whole body), and for each line: look up the item
  (missing → dropped: note or account deleted), check note live and not
  trashed, check `dek_version`, decrypt digests, `VectorCache.put_many/5`, emit
  token telemetry, mark `ingested`, insert the replay job (`EmbedNote` or
  `RebuildStaleNote`, same args as the original, `embed_lane: :batch`). Then
  the error file: `batch_expired` → item back to `pending` with `attempts + 1`;
  other errors → `pending` once, then realtime fallback. Finally deletes the
  output and error files and stamps `files_deleted_at`.
- **`VoyageBatchJanitor`** (cron hourly): fallback (5.6), deletes any file of a
  terminal batch still undeleted, cancels and requeues batches stuck past 14 h.

### 5.5 Results keyed by chunk content hash

`custom_id` maps to an item; the item's `cache_keys[i]` is the HMAC of the
digest of input `i`'s exact text under the pass model. A result is written to
the cache under that key and only a pass whose current text hashes to that key
ever reads it. Text that changed since submission hashes elsewhere, so its old
result is never used and expires with the cache's 24 h retention. No ordering
assumption, no per-line content check needed.

### 5.6 Expiry, idempotency, realtime fallback

- Resubmit: an expired or errored item returns to `pending` and rides the next
  batch with a new line id `"<id>:<n>:<attempt>"`. Ingest is idempotent (cache
  upsert `ON CONFLICT`, item state guard, replay job unique per note).
- Fallback: an item that is still not ingested **24 h after `first_queued_at`**
  or that expired twice is marked `dropped (fallback)` and its note gets an
  ordinary realtime job at priority 9 on its original worker (so rebuilds still
  pass `Rebuild.gate/1` and the maintenance bucket). Rationale: two 12 h
  windows is the most a system re-embed should wait; at most one realtime pass
  per item.
- A replay that finds new misses may re-batch at most twice per item lineage
  (`attempts`), then falls back the same way.

### 5.7 Deleted data (privacy and security boundary)

**The input JSONL holds note text in plaintext at Voyage** while a batch runs,
the same text a realtime request sends, but stored as a file for up to 12 h
(30 days if we forget to delete it). This is a new at-rest copy outside our
encryption, so:

1. Input file deleted the moment the batch is terminal; output and error files
   deleted right after ingest. The janitor retries every hour; any file older
   than 24 h raises an alert (`voyage_batch_file_delete_failures`).
2. **Account deletion:** a `VoyageBatchPurgeUser` job runs in the deletion flow:
   for each in-flight batch holding that user's items it cancels the batch,
   deletes its input file, and requeues the other users' items (they lose at
   most one batch of latency). Items cascade-delete with the user, and
   `Accounts.Lifecycle.hard_delete/2` runs the cascade before it enqueues its
   follow-up jobs, so the purge cannot look the user's items up afterwards:
   the batch ids are read and the purge job inserted in the same transaction
   as `mark_deleted_in_transaction!/1` (before the cascade), with the
   `voyage_batch_id`s as job args. The DEK is destroyed, so even a late
   output line cannot be decrypted or written.
3. **Note trash, purge, vault deletion:** results are dropped at ingest (note
   missing, trashed, or the `note_id` FK refuses the cache write). The text
   stays in Voyage's input file until the batch ends (at most 12 h) and is
   then deleted. Cancelling a shared batch for one note is not worth the
   requeue churn; accepted and stated here.
4. `custom_id` is an opaque uuid; no path, name, HMAC or tenant id goes to
   Voyage beyond the text itself.
5. Before enabling in prod: confirm Voyage's retention terms for Files and
   batch data in their DPA (not verified) and that our privacy policy's
   subprocessor wording covers stored batch files.

### 5.8 Metering

The lane changes the price we pay Voyage, not what the user is charged.

- Maintenance triggers (rebuild, upgrade, re-verify) stay `purpose:
  :maintenance`, debit `Rebuild.paced/1` / the maintenance bucket at submit
  (reservation), trued up at ingest with Voyage's `usage.total_tokens`.
- Woken Free notes keep their Free-bucket reservation from the pass (5.2);
  released if the item is dropped, trued up at ingest.
- The pay-once ledger (`notes.rebuild_paid_at`) stamps on the replay commit as
  today, so a fallback after ingest never pays twice.

### 5.9 Caps

- Our in-flight batch cap: 20 (`:voyage_batch_max_in_flight`), well under the
  org's 100, leaving room for manual work. Staging uses Ollama and CI a mock, so
  neither shares the org cap; a staging Voyage canary must use its own key.
- Inputs per batch: 20,000 (`:voyage_batch_max_inputs`, under the 100K limit)
  so one ingest streams about 200 MB and finishes well inside its timeout.
- Per line: existing `@embed_batch_size` 128 / `@embed_batch_bytes` 118,000.
- Lane flag: `ServiceConfig :voyage_batch_lane`, default off, plus a per-trigger
  allow list so the canary can start with `:rebuild` only. Off means every
  trigger resolves to realtime exactly as today.

### 5.10 Metrics and alerts

- `engram_prom_ex_voyage_embed_tokens_total` gains `lane=realtime|packed|batch`
  (batch tokens are emitted at ingest with the item's tier and trigger).
- `engram_prom_ex_voyage_batch_in_flight` (gauge), `..._pending_inputs`
  (gauge), `..._oldest_pending_age_seconds` (gauge: oldest `first_queued_at`
  of a non-terminal item, one indexed query per poll), `..._expired_total`,
  `..._dropped_total{reason=deleted|trashed|changed|dek_moved|account_deleted|fallback}`,
  `..._fallback_total`, `..._saved_usd_micros_total` (batch tokens x list price
  x 0.33), `..._file_delete_failures_total`.
- Alerts: oldest pending > 26 h; any file delete failure older than 24 h;
  in-flight at cap for > 1 h; expired rate > 10% of inputs over a day.

### 5.11 Staleness the user can see

Rebuild, upgrade and re-verify: the note stays searchable (old vectors), so
nothing to show. Woken Free notes and old repairs: already keyword-only today;
the embed-status endpoint (`EmbedStatusController`) gains `pending_batch` (count) and `pending_batch_eta`
(oldest `submitted_at` + 12 h) so the SPA's existing index status can say
"N notes finishing semantic indexing by about HH:MM". No new UI surface.

## 6. First sync at maximum realtime throughput

Today a bulk note is one `EmbedNote` job at priority 9 that sends its own
Voyage request (median 6 chunks, so mostly tiny requests). With 5 embed slots
per node, concurrency, not Voyage's limits, is the ceiling: at 0.5-1.5 s per
request (**est**, not measured here) that is roughly 3-10 notes/s, so a
2,000-note vault takes 3-11 min and a 20,000-note vault 35-110 min. Live edits
win every free slot (priority 0 vs 9) but can wait for a running bulk job to
finish.

Changes, all realtime:

1. **Packed lane.** A bulk-lane `EmbedNote` job claims up to 63 more pending
   bulk-lane jobs of the same vault (`FOR UPDATE SKIP LOCKED` on `oban_jobs`,
   the same claim shape `Jobs.reject_pending/3` uses), plans each note, sends
   the union of their cache misses as full requests (128 texts / 118 KB), fills
   the vector cache, then runs each note's ordinary pass, which commits from
   cache hits. About 20 median notes per request instead of one: roughly 10-20x
   fewer requests for the same tokens (same price; tokens are what Voyage
   bills). A note whose plan fails or parks on budget falls out of the pack and
   runs alone. Bounded work per job (64 notes, the pass byte budget).
2. **No reserved slots or budget for bulk.** `feat/first-sync-shaping`
   already ranks bulk-lane jobs behind live ones in `embed`, and its contract
   (`docs/api-contract.md`, workspace repo, "Bulk ordering") is "order, not a
   slower lane: with nothing else waiting it runs at once on full worker
   capacity". A separate `embed_bulk` queue (3 slots) or a bulk RPM cap
   (1,000 of 1,600) would cap an idle-system first sync at 3 of 8 slots and
   62% of the index RPM, breaking that contract and Todd's "maximum realtime
   throughput". What live work still waits on is a RUNNING bulk job, so bound
   that instead: one packed job is at most 64 notes and one pass byte budget
   (item 1), which caps a live edit's wait at one packed job's duration
   (measure it in item 5; target under 10 s). Packed requests are
   token-heavy, so the real ceiling becomes Voyage's TPM for our usage tier
   (**not verified**: read our tier and TPM in the Voyage dashboard; a higher
   tier is a spend decision for Todd).
3. **Live RPM reserve only if measured.** If item 5 shows live embeds
   throttled during first syncs, add a small live reserve (bulk refused at
   1,600 minus 200 RPM, live at the full 1,600) rather than a bulk cap; the
   idle-system cost is then 12.5% of RPM, not 37.5%.
4. **Recent notes first.** Within the bulk lane, notes modified in the last 30
   days get priority 8 instead of 9 (one field compare in
   `EmbedNote.priority_for/2`, which `feat/first-sync-shaping` introduces), so
   the notes a new user is most likely to search become semantic first.
5. **Measure.** Add `engram_prom_ex_first_sync_semantic_seconds` (time from a
   vault's first bulk create to its last bulk-lane commit) to set targets with
   data. Target to validate: a 2,000-note vault fully semantic in under 3 min.

## 7. Savings and cost

Batch-eligible spend after Todd's decision is small. From F7 (30 days, list
price): realtime-only work (edits $17.93, plus most of `reconcile`, which is
mostly first syncs and imports) stays at full price. The eligible part is the
woken Free notes and repairs inside `reconcile`, which the metric cannot split
today; upper bound is all of reconcile lite ($2.19) plus a share of reconcile
large, plus rebuilds ($0.03).

| | Batch-eligible spend / month | Saved / month (33%) |
|---|---|---|
| Today, realistic (lite reconcile + ~10% of large reconcile + rebuilds) | ~$3.1 | **~$1.0** |
| Today, upper bound (all reconcile) | $11.3 | $3.7 |
| 10x users, realistic | ~$31 | **~$10** |
| One full-corpus model or chunker rebuild (est. 100M large tokens today) | $12 per rebuild | ~$4 per rebuild (~$40 at 10x) |

Not counted: Voyage batch may sit outside realtime rate limits (not verified),
which would keep a rebuild from competing with live edits for RPM; and free
credits (F5) would make batch more expensive while any remain.

Engineering effort: batch lane about 8-10 engineer-days (client 1, tables and
RLS 1, lane resolver and batched pass 2, submit/poll/ingest/replay 2,
deletion/purge/cancel 1, metrics/alerts/status 1, mock-server tests and canary
1-2). First-sync packed lane about 4-5 days. Run cost: one `voyage_batch` queue
slot, a few MB of item rows, negligible Files storage.

**Open product question for Todd:** at about $1/month saved today (about
$10/month at 10x), the batch lane pays back its 8-10 days only at much larger
scale or across several full rebuilds. Recommended order: ship the first-sync
packed lane (section 6, direct sales value) first; build the batch lane next
only if a full model or chunker rebuild is scheduled or batch-eligible spend
passes about $100/month. Phase 0 of the plan (split the `reconcile` label) is
cheap and gives the real number either way.

## 8. Not in scope

- Contextualized-embedding batches, rerank batches.
- Batch for query embeddings (always realtime).
- Changing tiers, caps or the Free bucket size.
- Self-host behaviour (unchanged; the resolver returns realtime).
