# Voyage Batch lane and first-sync throughput (implementation plan)

_2026-12-04. Plan only, no code. Spec:
`docs/superpowers/specs/2026-12-04-voyage-batch-lane.md` (decisions, facts F1-F11,
per-trigger lane table)._

Start gate: `fix/recap-requeue-loop` and `feat/embed-on-settle` merged (both
edit `embed_note.ex`); Phase 2 also needs `feat/first-sync-shaping`
(`lane: :live | :bulk`, `priority_for/2`). Rebase onto main before each phase.

Rules for every task: TDD (failing test first, say which test proves the fix),
targeted `mix test <file>` with a fresh `MIX_TEST_PARTITION`, no full suites or
local NIF builds on shared boxes, signed conventional commits, no em dashes,
one PR per phase. Every new knob defaults to today's behaviour.

## Phase 0: measure first (0.5 day, 1 PR)

0.1 Split `trigger=reconcile` in `Engram.Embedders.UsageLabels` into
`bulk` (lane `:bulk` or never-embedded first sync), `wake` (`WakeBudgetParked`),
`repair` (reconcile sweep, re-verify). Files: `embedders/usage_labels.ex`,
`workers/embed_note.ex` (`embed_trigger/1`), `prom_ex/indexing.ex`,
`docs/context/embed-cost-metrics.md`.
Test: `embed_trigger/1` returns each new value for a job of each shape (fails
today: all return `:reconcile`).

0.2 Keep the original trigger on retries (`trigger` arg carried in job args;
`retry` becomes a separate boolean label). Test: a second-attempt rebuild job
reports `trigger=rebuild, retry=true`.

After two weeks of data, re-run the savings table in spec section 7 and bring
it to Todd with the go/no-go for Phase 3+.

## Phase 1: lane resolver, realtime only (1 day, 1 PR)

1.1 `Engram.EmbedLane.resolve(job_or_args, note)` → `:inline | :packed |
:batch`, a pure function implementing spec section 3. Off (`ServiceConfig
:voyage_batch_lane` false, the default, or embedder not Voyage, or billing off)
it never returns `:batch`. New: `lib/engram/embed_lane.ex`.
Tests: one per table row, plus self-host and flag-off cases; a property test
that no input with priority 0 resolves to `:batch`.

1.2 `EmbedModels.same_space?/2` (family table, voyage-4 family true). Upgrade
resolves to `:batch` only when true. Test: lite → large true; an unknown model
false.

1.3 Thread `embed_lane` through `EmbedNote.perform/1` opts and
`Indexing.index_note_with_usage/4` opts (no behaviour change yet). Test: the
resolved lane reaches `embed_dense/3` (process-dictionary probe in test).

## Phase 2: first-sync packed lane (4-5 days, 1 PR)

2.1 No `embed_bulk` queue and no bulk RPM cap (spec section 6 item 2: they
would break the "order, not a slower lane" contract of `feat/first-sync-shaping`).
Instead bound one packed job's duration. Test: an idle system runs bulk-lane
jobs on every `embed` slot; a live edit enqueued during a packed job starts
within one packed job's duration.

2.2 Live RPM reserve (spec section 6 item 3) only if 2.6 shows live embeds
throttled during first syncs; skipped otherwise.

2.3 Pack claim: `Engram.Jobs.claim_pending/3` (extend the existing
`reject_pending` claim, do not copy it) takes up to 63 more pending bulk
`EmbedNote` jobs of the same vault, `FOR UPDATE SKIP LOCKED`, and completes
them as `packed_into: <job id>`. Test: two concurrent packers never claim the
same job; a claimed job whose note fails is re-inserted alone.

2.4 Packed fill: plan each claimed note up to the cache lookup (reuse
`prepare_chunks` planning and `with_cache_lookup/4`), union the misses,
`embed_misses/2` over the union (it already writes the cache per Voyage
batch), then run each note's ordinary pass. Test: 20 notes of 6 chunks make
1 Voyage request (mock counts calls) and each note commits with 0 extra calls;
a note edited mid-pack is embedded by its own edit job.

2.5 `priority_for/2`: bulk notes with `mtime` within 30 days → 8. Test.

2.6 Metric `engram_prom_ex_first_sync_semantic_seconds` and a Grafana panel.
Verify on staging (Ollama nano) that a 2,000-note synthetic vault drains while a
live edit's embed latency stays under its settle window.

## Phase 3: Voyage Files and Batches client (1 day, PR A of the batch lane)

3.1 `Engram.Embedders.VoyageBatch` (same Req base, auth and telemetry
conventions as `Embedders.Voyage`): `upload_jsonl/1`, `create_batch/2`
(`request_params`: confirm spelling against the API reference, spec F2),
`get_batch/1`, `cancel_batch/1`, `stream_file/2` (Req `into:` line callback),
`delete_file/1`. Tests against `Req.Test` stubs built from the documented
request and response lines (spec F1-F4), including an error file with
`batch_expired` and a 500 line.

3.2 Confirm in the API reference: cancel endpoint, whether deleting an input
file mid-batch breaks it, `encoding_format: base64` support in batch (would cut
output size about 2.5x). Record answers in `docs/context/voyage-batch.md`.

## Phase 4: items, batched pass, submit (2-3 days, PR B)

4.1 Migration: `voyage_batch_items` (RLS FORCE on `user_id`, cascades, index on
`(state, model, first_queued_at)` and on `batch_id`) and `voyage_batches`
(spec 5.3). Follow `docs/context/data-migrations-ledger.md` conventions.
Schema change: needs Todd's yes before the prod deploy.

4.2 Batched pass: in `Indexing.embed_dense/3`, lane `:batch` with misses →
insert the item (cache keys, DEK-encrypted digests, reservation) and return
`{:error, :embed_batched}`; `EmbedNote` / `RebuildStaleNote` treat it like
`:embed_continues` (no commit, reservation kept, no retry, no poison). Tests:
the note's index is unchanged after a batched pass; zero Voyage calls; a pass
with zero misses commits normally; a rebuild's maintenance bucket shows the
reservation.

4.3 `VoyageBatchSubmit` (cron every 15 min + kick at 20,000 pending inputs):
group by model, page, decrypt and re-plan per tenant, drop keys whose text is
gone, drop items whose note is trashed or gone or whose account is marked
deleted, build JSONL, upload, create, mark submitted, schedule poll. Respect the
in-flight cap (20) and inputs cap (20,000). Tests: two models make two
batches; at the in-flight cap nothing is submitted; a user's text never
appears in any table or log (grep the captured log).

## Phase 5: poll, ingest, replay, fallback (2 days, PR C)

5.1 `VoyageBatchPoll` with self-rescheduling backoff; deletes the input file
at terminal status. Test: `in_progress` reschedules; `completed` inserts one
ingest job and deletes the input file once.

5.2 `VoyageBatchIngest`: stream output lines, drop rules (note missing,
trashed, DEK moved), `VectorCache.put_many/5`, token telemetry with
`lane=batch`, replay job per note, error-file handling, delete output and error
files. Tests (each fails before the code): a result for text changed since
submit is never read by the replay pass; a result for a trashed note is
dropped and counted; an ingest run twice writes nothing new and inserts no
second replay; a 20,000-line output keeps process memory bounded (assert on
`:erlang.process_info(self(), :memory)` with a generated stream).

5.3 Fallback and janitor (spec 5.6): 24 h from `first_queued_at` or a second
expiry → realtime job on the original worker at priority 9. Test with a
frozen clock.

5.4 Metering true-up at ingest; release on drop/fallback. Test: reservation
minus actual tokens is returned to the Free bucket and to the maintenance
bucket.

## Phase 6: deletion boundary, metrics, status (1-2 days, PR D)

6.1 `VoyageBatchPurgeUser` in the account-deletion flow: cancel batches holding
the user's items, delete their input files, requeue other users' items. The batch ids are read and the job
inserted in the `mark_deleted` transaction, before `hard_delete/2` cascades the
items away (spec 5.7). Test: through `Lifecycle.delete_account/2` (the real
cascade, not a direct job call), the stubbed Voyage saw cancel + delete for the
user's batch; no item of the user remains; other users' items are `pending`
again. Fails if the purge reads items after the cascade.

6.2 Metrics and alerts from spec 5.10 (PromEx plugin + `engram-infra`
`grafana_alerts.tf` PR, staging first). Test: gauge values from seeded items.

6.3 Embed-status endpoint (`EmbedStatusController`) adds `pending_batch` and
`pending_batch_eta`; OpenAPI schema; SPA string only where status already
shows. Test: controller test with seeded items.

6.4 Context doc `docs/context/voyage-batch.md` + INDEX trigger line.

## Rollout

1. Merge with `:voyage_batch_lane` off: no behaviour change (Phase 1 tests
   prove off = today).
2. Staging: Voyage stubbed in CI; one staging run with a dedicated Voyage key
   (its own org, so the 100-batch cap and Files are not shared), lane on for
   `:rebuild` only, a forced chunker re-stamp on a test vault.
3. Prod canary (needs Todd's yes): confirm Voyage free credits are exhausted
   (spec F5) and the DPA retention terms (spec 5.7); turn on `:rebuild` and
   `:upgrade`; watch `saved_usd`, `expired`, `oldest_pending_age`, file deletes
   for a week; then `:wake` and `:repair`.
4. Rollback: flag off. Pending items fall back to realtime via the janitor
   within 24 h; nothing else to undo.

## Effort

Phase 0: 0.5 d. Phase 1: 1 d. Phase 2 (first sync): 4-5 d. Phases 3-6 (batch
lane): 8-10 d (the phases above sum to 6-8 d; the rest is the staging canary
and mock-server work in Rollout, as spec section 7 counts it). Recommended: Phases 0-2 now; Phases 3-6 on Todd's go after the
Phase 0 numbers (spec section 7 open question).
