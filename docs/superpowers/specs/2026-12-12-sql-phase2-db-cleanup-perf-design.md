# SQL rework phase 2: prod DB cleanup and performance (design)

_2026-12-12. Status: DRAFT design. Direction approved by Todd on 2026-12-12
("I ideally want all of those done"); every prod step below still needs its
own yes. Docs only, no code. The ordered release train is in
`docs/superpowers/plans/2026-12-12-sql-phase2-db-cleanup-perf.md`._

## 0. What this is, in one paragraph

Prod Postgres is 9.25 GB, and Todd sees notes queries that take over 1
second. Tonight's read-only audit found that the slow queries come from a
handful of background jobs and two user paths that read thousands of disk
pages one at a time, and that about 2.6 GB of the database is reclaimable
without changing the product, plus about 1.5 GB more if each note body is
stored once instead of twice. This doc merges that audit with what is left
of the SQL rework (the 12-03 scale audit, the open issues and the path
retirement) into one effort with six workstreams:

- **A. Slow queries:** fix the 1 s+ lines (index and query changes).
- **B. Store each note body once:** keep the CRDT state, derive the text.
- **C. Storage cleanup:** dead columns, bloated tables and indexes.
- **D. Data retention:** trash purge, S3 and Qdrant leftovers, analytics.
- **E. 1M-user items** from the 12-03 audit, each marked done, open or
  needs Todd.
- **F. Rules** every step follows.

### Inputs

- Workspace `reports/2026-12-12-db-cleanup-audit/leftovers.md` (storage,
  called "leftovers" below) and `performance.md` (slow queries, called
  "perf" below). Measured 2026-12-13 02:45-03:40 UTC, read-only, prod at
  backend `6d4589ed9` (release 0.113.0, after the `chunks` drop).
- Workspace `docs/context/prod-db-storage-audit-2026-11-29.md` and
  `docs/context/prod-db-scale-audit-1m-2026-12-03.md` (findings F1 to F13).
- `docs/superpowers/plans/2026-12-10-r5-drop-chunks-table.md` (the pattern
  for a contract release), `docs/context/rollback-floor.md`,
  `docs/context/dropped-column-toast-residue.md`,
  `docs/context/native-nifs.md`, `docs/context/rls-leakproof-index-quals.md`,
  `docs/superpowers/specs/2026-12-10-crdt-compaction-epoch.md`.
- Issues Engram#2402, #2523, #2172, #1509, #2655, #2656, #2822, #1715;
  engram-infra#2192 and #2193.

### Terms used below (defined once)

- **CRDT state** (`note_bodies.crdt_ct`): the encrypted Yjs/Yrs document
  that clients merge their edits into. It holds the text plus per-character
  identity. Losing or rebuilding it mints a new "lineage" and can double
  text on clients (see `crdt-lineage-generation.md`), so it is never dropped.
- **Content** (`note_bodies.content_ct`): the encrypted plain text of the
  note, written next to the state on every save.
- **NIF:** a Rust function called from Elixir (`native/engram_native`).
- **TOAST:** where Postgres stores large values out of the main row; it is
  most of `note_bodies` on disk.
- **RLS** (row level security): every tenant query carries the rule
  `user_id = <tenant>`, checked on every row.
- **Index-only scan:** Postgres answers from the index alone without
  reading the table row. Under RLS this only works if the index also
  carries `user_id`.
- **Covering index:** an index with extra columns stored in it
  (`INCLUDE (user_id)`) so the query can stay index-only.
- **Partial index:** an index that holds only rows matching a condition.
- **HOT update** (heap-only tuple): an update that rewrites the row on the
  same page without touching any index. Cheap. It needs free room on the
  page and no indexed column changed.
- **Fillfactor:** how full Postgres packs a table page on insert; the rest
  is kept free for HOT updates.
- **Repack** (`pg_repack`): rewrites a table online to give back the space
  held by dead rows and dropped columns. `Engram.Release.NotesRepack` runs
  it for `notes` behind a flag and a disk check.
- **REINDEX CONCURRENTLY:** rebuilds a bloated index without blocking writes.
- **WAL:** the write-ahead log; every change is written there first.
- **PITR:** point-in-time recovery from RDS backups.
- **Expand / contract:** add the new thing first (expand), switch readers,
  stop writers, then remove the old thing (contract), each in its own
  release so a rollback always lands on code that understands the data.
- **Rollback floor:** the oldest release prod may be rolled back to
  (`priv/release_floor`, today `release-v0.111.0`). Raising it is Todd's
  decision (`docs/context/rollback-floor.md`).
- **p50 / p99:** the median and the slowest 1 in 100 of a measurement.
- **est:** estimated from a sample, not measured directly.

## 1. Where we start (measured 2026-12-12/13)

| What | Value |
|---|---|
| Database size | 9,254 MB; free storage ~9.9 GB of 20 GB allocated (autoscale max 100 GB); organic loss ~60 MB/day |
| Instance | db.t4g.medium (2 vCPU, 4 GB RAM), `shared_buffers` 910 MB, PG 18.3 |
| Load | 0.02 average active sessions over 7 days, CPU 7%, 47 connections, pool wait 33 microseconds |
| Slow log | 531 statements over 1 s in 14 days (66 shapes); 345 from app roles on notes-family tables |
| Why slow | serial cold page reads at 0.6 ms each (`IO:DataFileRead` 80-100% of each slow statement); no lock waits, no swap, no CPU spike |
| Biggest tables (MB) | note_bodies 4,078; chunk_points 1,499; notes 812; note_links 660; analytics_events 525; note_attrs 472; name_terms 416 |
| Reclaimable | ~2.6 GB est without B; ~4.1 GB with B |
| Release | 0.113.0 live (R5 dropped `chunks`); floor release-v0.111.0 |

## 2. Workstream A: slow queries

### Problem (perf section 1)

Three code patterns make a query read 1,000 to 240,000 table pages that are
not in memory:

1. A partial index whose condition is wider than the query.
2. Indexes without `user_id`, so RLS forces a table read per index entry.
3. Batch jobs that walk a whole vault or table to find a few rows.

| # | Statement | Lines in 14 d | p50 / max | Who sees it |
|---|---|---|---|---|
| A1 | ReconcileEmbeddings fleet sweep (`reconcile_embeddings.ex:410`), every 3 h | 131 | 4.1 / 7.6 s | background |
| A2 | BackfillCrdtHead vault walk (`backfill_crdt_head.ex:243`), hourly at :48 | 44 | 2.0 / 11.6 s | background |
| A3 | Exact point count per user (`indexing.ex:1012`), inside an embed pass; budget sweep lateral (`reconcile_embeddings.ex:1154`) | 25 + 28 | 10.3 / 13.9 s; 2.6 / 12.9 s | user (embed stall) |
| A4 | Name search postings count (`name_terms.ex:1014`) | 13 | 1.2 / 1.7 s | user (search) |
| A5 | OrphanSweep `chunk_page` (`point_ids.ex:78`), daily 11:00 | 41 | 1.1 / 1.3 s; top statement by total time, 418 s/week | background |
| A6 | DailySnapshot counts (`insights/snapshot.ex:382,453`), CrdtBloatSweep hourly aggregate | 55 + 34 | up to 7.8 s; 1.6 / 2.5 s | background |

Plus two non-slow-line costs: the `notes` HOT ratio is 37% (5.70M updates,
2.11M HOT) with 61% of non-HOT updates caused by "page full", and the
per-transaction tenant preamble (`BEGIN`, two `set_config`, `SET
statement_timeout`, `COMMIT`) costs ~4,500 s/week of app-side time, a
quarter of all app query time.

### Design

| # | Change | Shape |
|---|---|---|
| A1 | New `notes_reconcile_due_v3` whose condition is exactly the query's: `(embed_hash IS NULL OR embed_hash <> content_hash OR (dense_indexed_hash IS NULL AND index_tier IS NULL)) AND (embed_budget_parked IS NOT TRUE OR embed_hash IS DISTINCT FROM content_hash)`. Built CONCURRENTLY with `BoundedIndexBuild`; v2 dropped one release later | migration |
| A2 | `WarmCrdtHeads` passes the cold note ids it already found into `BackfillCrdtHead`, which checks only those (`IdWindows.by_id/2`, already used by `live_pairs/1`). The full vault walk stays only for the "split" shape, daily | code |
| A3 | (a) Covering index `chunk_points (note_id, position) INCLUDE (user_id, token_count, char_end)`; old `chunk_points_note_id_position_index` dropped one release later. (b) The per-embed budget check trusts the stored counter `note_index_state.points` (sum equals the exact count for the biggest tenant today: 239,515); the exact count runs only from the daily budget sweep | migration + code |
| A4 | Covering unique index `name_terms (vault_id, dim, ref_kind, ref_id) INCLUDE (user_id)`; next release swaps the primary key onto it (`ADD CONSTRAINT ... PRIMARY KEY USING INDEX`) and the old key goes | migration |
| A5 | Covering unique index `chunk_points (point_id) INCLUDE (note_id, user_id)`; next release swaps `chunk_points_pkey` onto it. Drop `chunk_points_with_display_index` (74 MB, 0 scans since 11-02) in the same contract release | migration |
| A6 | DailySnapshot: `count()` instead of `count(x.id)` (index-only plan: cost 1,760 vs 408). CrdtBloatSweep: rolling id window per run instead of the whole table (12-03 F7). `TenantScan.user_ids/0`: keyset pages instead of one list of every user | code |
| A7 | Fold `statement_timeout` into the tenant `set_config` round trip (`set_config('statement_timeout', ...)` in the same SELECT): one fewer round trip per tenant transaction | code |
| A8 | `ALTER TABLE notes SET (fillfactor = 70)` (metadata only; applies to new pages, fully after the next `notes` repack) | migration + data window |
| A9 | Move embed bookkeeping off `notes` (12-03 F3, approved 12-03): writers update only `note_index_state`, the reconcile index moves there, the `notes_sync_index_state` trigger and the 19 columns go. Three releases (readers, writers, contract) | code, 3 releases |

Cost per operation after the change (constant-time rule, section 7):

- A1: O(truly due notes), not O(every keyword-only note).
- A2: O(cold notes), not O(notes in the vault).
- A3: per embed check O(1) (one counter row); exact count O(points of one
  user) from index pages only, daily.
- A4: O(postings read, capped at 2,000) index pages, no table reads.
- A5: O(points) but sequential index pages, daily.

Why `INCLUDE (user_id)` works under RLS: the policy is `user_id = (SELECT
current_setting(...))`, a plain uuid equality against an InitPlan parameter,
and `uuid_eq` is leakproof, so Postgres can check it on the index entry
(`docs/context/rls-leakproof-index-quals.md`). The plan tests must prove it
as `engram_app` under RLS, not as the maintenance role.

Index cost: +~35 MB (name_terms) and +~27 to 60 MB (chunk_points), less the
74 MB display index and the old indexes they replace. The rebuilt indexes
start unbloated, so A3 to A5 also do the REINDEX work of section 4 for
`name_terms_pkey` (~65 MB of bloat) and the two chunk_points indexes
(~100 MB).

### Release sequence and rollback floor

- Expand (T1): A1, A3, A4, A5 new indexes; A2, A3(b), A6, A7 code; A8
  setting. All additive. A rollback to 0.113.0 keeps working (an extra index
  is ignored, the counter is still maintained). No floor raise.
- Contract (T2): drop `notes_reconcile_due_v2`, old chunk_points and
  name_terms indexes, swap the two primary keys, drop
  `chunk_points_with_display_index`. A rollback to T1 is fine (T1 code reads
  through the new indexes). A rollback below T1 runs correctly but slower
  (Postgres picks another plan), so no floor raise is needed for
  correctness; the plan still holds the floor at T1 from T3 on for other
  reasons.
- A9 (F3): T2 readers read `note_index_state`; T3 writers write only
  `note_index_state` (floor raised to T2, because 0.113.0 reads the notes
  columns); T4 drops the trigger and columns (floor raised to T3).

### Gates and tests (each fails on main, passes with the change)

- Plan tests in the existing style (`test/engram/*_plan_test.exs`,
  `QueryPlan.fresh!`): as `engram_app` under RLS on a seeded big vault,
  A3 and A4 assert `Index Only Scan` with heap fetches bounded; A1 asserts
  `notes_reconcile_due_v3` and that floor-tier notes are not in it; A5
  asserts an index-only walk.
- A2: a test seeds a vault with 1 cold note among 1,000 and asserts the job
  reads only the cold id (query counter), red on main.
- A3(b): a test asserts the embed path issues no `chunk_points` count.
- A6: plan test for the `count()` shape; CrdtBloatSweep window test.
- A7: `test/engram/query_budget_test.exs` budgets drop by one per tenant
  transaction.
- Prod check after each release: the slow log (`log_min_duration_statement`
  1000) shows 0 lines for each fixed shape for 7 days; Performance Insights
  `IO:DataFileRead` load down.

### Prod steps that need Todd's yes

- Each release (normal release yes).
- The `notes` repack that makes fillfactor 70 take full effect (data
  window W1).

### Expected gain

- A1: 4.1 s to under 50 ms (est) per 3-hourly run; ~25% of all slow lines.
- A2: 2 to 11 s to under 20 ms hourly.
- A3: 10 to 14 s to ~0.3 s (est); ends the user-facing embed stall.
- A4: cold name search 1.2 s to under 20 ms (1,894 to ~15 buffers per term).
- A5: ~60 s to ~6 s per daily run (est); 418 s/week off the top statement.
- A6: DailySnapshot ~20 s to ~5 s nightly (est); bloat sweep bounded.
- A7: one round trip (~0.3 to 0.5 ms est) off 1.74M transactions a week.
- A8: HOT ratio 37% to ~55-60% (est); +~125 MB of `notes` heap.
- A9: ~115k of ~153k weekly `notes` updates leave `notes`; HOT toward ~90%
  (est); ~57 MB of columns and one trigger write per save gone.

## 3. Workstream B: store each note body once

### Problem

`note_bodies` keeps two encrypted copies of every note: the text
(`content_ct`, ~1,490 MB est) and the CRDT state (`crdt_ct`, ~1,520 MB est).
State/content ratio ~1.02 in three audits (11-29, 12-03, 12-12): the state is
the text plus small per-character metadata, not bloat. Todd 12-12: store it
once. At 1M users this is ~0.9 TB (est, 12-03 F8).

### Design: keep the state, derive the text on read

The CRDT state is the only copy that cannot be rebuilt (rebuilding it mints
a new lineage). The text can always be computed from it. So `content_ct`
goes and every text reader derives the text from `crdt_ct`.

1. **One NIF call per note.** Add `engram_native` function
   `crdt_text(state, kind)`: Yjs update bytes in, the projected note text
   out, byte for byte what `CrdtBridge.project_doc/1` returns today
   (frontmatter map projected by `Frontmatter.project/4` plus body, the raw
   frontmatter fallback, canvas notes through the canvas projection). Today
   that projection is Yex (already Rust) plus Elixir frontmatter code; the
   port moves the whole projection into Rust so a read is one call with no
   `Yex.Doc` resource and no per-key round trips (Rust-first rule,
   `docs/context/native-nifs.md`). Golden tests pin byte identity against
   the Elixir projection, because `content_hash` must not move (a moved hash
   means a paid re-embed).
2. **One reader function.** `NoteBody` gains one text function every reader
   calls. Today 14 modules name `content_ciphertext`: `notes.ex`,
   `sync_controller.ex` (sync pull), `workers/embed_note.ex` (search
   indexing), `accounts/export/streamer.ex` (export), `notes/revisions.ex`,
   `notes/crdt_checkpoint.ex`, `workers/crdt_bloat_sweep.ex`,
   `crypto/user_dek_rotation.ex`, `workers/reencode_envelopes.ex`,
   `crypto/aad_rebind.ex`, plus `crypto.ex`, `envelope.ex`, `note.ex`,
   `note_body.ex`. They move to the one function; none decodes on its own.
3. **Workers without a CRDT room.** EmbedNote, export and sync pull do not
   open a room today; they read the stored row. They keep doing that: the
   derive reads the same stored `crdt_ct` from the same row, so no room is
   started. Freshness is unchanged because `content_ct` and `crdt_ct` are
   written together by `NoteBody.put!/2` at each checkpoint (to be verified
   by the drift audit, B0).
4. **Writers.** Stop writing `content_ct`. `content_hash` stays a column,
   computed by the writer from the text it already holds.
5. **Things that use the text copy as a reference** and need a rework:
   - `CrdtCheckpoint.ensure_projection_safe/2` compares the doc against the
     stored text so an empty doc never overwrites a real body. Without
     `content_ct` it compares against the stored `content_hash` and byte
     size instead.
   - CrdtBloatSweep's state/content ratio uses `byte_length(:content)`; it
     moves to a stored text-size column (the one `DataMigrations.NoteSizes`
     fills; verify the column name in B1).
   - Notes with NULL `crdt_ct`: `BackfillCrdtState` must be done (0 live
     notes with NULL state) before the read switch, or those notes would
     read blank.

### Gate: the decode bench and the drift audit (B0, before any release)

Measured on a prod-shaped corpus in CI or staging, never on the shared box,
and never printing note text:

- **Decode bench** per size bucket (under 4 KB, 4-64 KB, 64 KB-1 MB, 1-10
  MB) for each hot read path:

  | Path | Today | Pass if added time is |
  |---|---|---|
  | Sync pull (one catch-up page) | decrypt + decompress per note | p99 under 2 ms per note under 64 KB; whole page under 50 ms |
  | MCP `get_notes` (4-query budget) | same | p99 under 5 ms per call at the batch cap |
  | Web note view | same | p99 under 10 ms for notes up to 1 MB |
  | Search indexing (EmbedNote) | same | under 2% of current pass time |
  | Export | streamed | total time under +20% |

  Also measured: peak native memory per decode (the 0.5 vCPU, 2 GiB tasks),
  and CPU seconds per day at today's read volume (from PromEx read counts).
- **Drift audit:** a read-only maintenance job, run on staging and then on
  prod with Todd's yes, that decodes every note's state and compares the hash
  of the derived text with the hash of `content_ct`. It reports counts by
  kind and size bucket only. Pass: 0 mismatches. Any mismatch is root-caused
  before B2; an unexplained mismatch is a fail (standing rule).
- **Shadow mode in prod** (B1): the derive runs next to every real read on a
  sample, compares, and counts mismatches; it still returns `content_ct`.
  Pass: 0 mismatches for 7 days.

### Honest risk

- **Wrong text served.** A projection bug would show users a different body
  than they wrote, and after B4 there is no second copy to repair from. This
  is why B has three gates (golden tests, prod drift audit, 7-day shadow)
  and why the drop comes two releases after the read switch.
- **CPU on hot paths.** Every read pays a Yrs decode (state size, so
  O(note size)). Bodies are already O(note size) to decrypt and decompress,
  so the order does not change, but the constant does. The bench decides.
- **Large or bloated states.** 66 notes hold 1,000-2,500 client ids (one at
  45x its text). Their decode is slow; the compaction spec
  (`2026-12-10-crdt-compaction-epoch.md`) shrinks them first.
- **Rollback.** Once `content_ct` stops being written (B3), a release that
  reads it would serve stale text, so the floor must be at the read-switch
  release before the write stop.

### If the bench fails: alternatives, in order

1. **Size split:** derive only for notes under a size threshold where the
   bench passes; keep `content_ct` for larger notes. Worth it only if most
   bytes sit in notes under the threshold (measure the byte distribution in
   B0).
2. **Bounded text cache:** a per-node in-memory cache of derived text keyed
   by `(note_id, crdt_head)`, capped in MB, for the hot read paths. Cuts
   repeat decodes; does not help cold reads.
3. **Compacted state:** compaction (lineage generation spec) shrinks
   bloated states but not normal ones: the 11-29 audit found deletion
   history is ~27 B per checkpoint, so a typical note's state is already
   close to its text. It fixes the slow tail, not the average.
4. **Stop:** keep both copies and take only the ~750 MB `note_bodies`
   repack (section 4). The CRDT state is never dropped in any option.

### Release sequence and rollback floor (R8 pattern)

| Release | Step | Rollback floor |
|---|---|---|
| B0 | Bench + drift audit (no release) | unchanged |
| B1 (T2) | NIF + one reader function + shadow compare (flag `body_from_state`, default off; shadow on). `content_ct` still read and written | unchanged |
| B2 (T3) | Read switch: readers derive text (flag on). `content_ct` still written, so a rollback to B1 is safe | unchanged |
| B3 (T4) | Write stop: new saves write `content_ct` NULL | raised to B2 (releases below B2 read `content_ct`) |
| B4 (T5) | Drop `content_ct`; repack `note_bodies` | raised to B3 (B2 still selects the column) |

Flag `body_from_state` off at B2 flips readers back to `content_ct` with no
deploy. After B3 the flag can no longer go off for rows saved since B3, so
B3 waits for a 7-day clean B2.

### Gates and tests

- Golden byte-identity: every fixture note (markdown, frontmatter edge
  cases, canvas, empty, 10 MB, CJK, CRLF) projects identically through the
  NIF and through `CrdtBridge.project_doc/1`; red until the NIF exists.
- A property test with random edit sequences on a Yex doc: NIF text equals
  `project_doc` after every step.
- `ensure_projection_safe` test: an empty doc over a non-empty body is
  refused using `content_hash`, with `content_ct` NULL.
- Rollback-compat pair `ci/rollback-compat/body-once-write-stop` (B3 rolled
  back to B2) and `body-once-drop` (B4 to B3).

### Prod steps that need Todd's yes

The drift audit on prod data; B2 read switch (flag PR); B3 write stop
(release + floor raise); B4 column drop + repack (snapshot, window).

### Expected gain

~1.5 GB of 9.25 GB now (est 1,490 MB, after the B4 repack); ~0.9 TB at 1M
users (est). Each save writes about half the body bytes (the body insert is
the #6 statement by total time, 91 s/week, and a WAL driver); DEK rotation
and the `reencode_envelopes` job do half the work.

## 4. Workstream C: storage cleanup

### Problem and design (leftovers rows 2-6, 8-12)

| # | Item | Measured size | Design |
|---|---|---|---|
| C1 | `chunk_points.display_ct`: second encrypted text copy for old big-note chunks, writes stopped 12-03, still read | ~620 MB column (est, 643k rows) + 74 MB index + ~230 MB heap slack | Stop the reads (search snippets come from body slices, the `slice_sum` path exists); keep the DEK re-key of the column until it is dropped, so a rollback still reads valid ciphertext. Then drop the column and `chunk_points_with_display_index`, then repack `chunk_points`. No NULL backfill: the repack after the drop reclaims the bytes in one pass |
| C2 | `note_bodies` TOAST slack | ~750 MB est (range 600-900): 4,005 MB on disk vs ~3,010 MB payload | Extend `Engram.Release.NotesRepack` from one table to a table list (same flag-gated, disk-floored run, one ledger per table). Repack now; repack again after B4 |
| C3 | Index bloat | ~430 MB est | `REINDEX INDEX CONCURRENTLY`, one index at a time, in a quiet window: `note_attrs_vault_id_key_id_h_index` (~95 MB), `note_links_pkey` (~70), `note_links_source_note_id_position_index` (~55), `note_attrs_pkey` (~15). `name_terms_pkey` and the chunk_points indexes are rebuilt by A3 to A5 instead. Optional: replace `note_links_pkey` (surrogate `id`) with `(source_note_id, position)`, already unique, after an `id` reader check (12-03 F9g, ~98 MB) |
| C4 | Date-sort indexes `notes_eff_updated_live`, `notes_eff_created_live` | 66 MB, 56 scans in 41 days | Keep unless Todd agrees the sort-by-date listing can use `notes_recent_index` or an in-memory sort capped per page. Product call |
| C5 | Empty indexes `note_links_link_keys_stale_index` (21.6 MB, 0 entries), `attachments_link_keys_stale_index` (6.5 MB, 423 entries) | ~27 MB | Drop if no writer can still mark keys stale (check `links.ex:1402`); otherwise REINDEX, which shrinks them to a few pages |
| C6 | `embedding_cache_pkey` | 47 MB for 15.5k rows | Add to the daily `Oban.Reindexer` list (it already reindexes `oban_jobs`); the table churns 1.96M rows, so a one-off would regrow |
| C7 | `notes` legacy path/folder columns on live rows (#2523 remainder) and trigger-only columns (`tag_ids`, `content_digest`, `parse_code`, `link_keys_v`, `basename_id`) | ~66 MB + ~15 MB est | Path: a paced DataMigration NULLs `path_*` on live rows only (tombstones keep their path, the shape CHECK requires it); `folder_*`/`folder_id` readers move to `folder_ref_id`; then drop `notes_folder*`. Trigger-only columns leave the trigger and schema in A9's contract release |
| C8 | Redundant indexes | ~55 MB | One CONCURRENTLY migration: put the INCLUDE of `folders_live_name_ids` on the unique `folders_live_name`, drop the copy; drop `attachments_folder_ref_live` (prefix of `_live_id`), `attachments_name_key_live` (8 scans), `vault_daily_metrics_user_id_index`, and `notes_user_id_vault_id_folder_hmac_index` after a 1-week scan re-check |
| C9 | `wal_keep_size` 256 MB with no replicas or slots | ~448 MB of WAL on disk; up to ~190 MB freeable at 64 MB | Set to 64 MB in the RDS parameter group (engram-infra `main/envs/prod/rds.tf`). Gate: AWS doc check that PITR uses archived WAL, not `wal_keep_size` (not verified in two audits) |
| C10 | Manual RDS snapshots (backup storage, not DB disk) | 3 x 20 GB allocated | Delete `pre-r5-drop-chunks` of 12-11 once the 12-12 one is confirmed as the pre-drop copy |

Already done, close or skip: #2402 (notes body ciphertext: notes TOAST is
2 MB, was 2,448 MB), dropped-column residue (~0 MB), tables, functions and
triggers (nothing unused), Oban, client_logs, embedding_cache retention.

### Release sequence and rollback floor

- T1: C1 read stop (code; the column is still re-keyed); C2 repack code
  (table list); C6 Reindexer entry.
- W1 (data window): C2 `note_bodies` repack; C3 REINDEX batch; the `notes`
  repack for A8.
- T2: C5, C8 index drops; C7 path NULL DataMigration (kill switch, paced).
- T3: drop `display_ct` and its index. Needs the floor at T1 or later,
  because 0.113.0 selects `display_ct` (Ecto lists it) and errors once it
  is gone; T3 raises the floor to T2 anyway (A9, E-F5).
- W2: `chunk_points` repack.
- T4/W3: notes column contract (A9, C7) and a `notes` repack.

Disk check for repacks: `NotesRepack.need_bytes/1` = repacked size + WAL
margin + 3 GiB hard floor + margin. For `note_bodies` (~3.3 GB after
repack) that is roughly 8 to 8.5 GB of the ~9.9 GB free (est). It fits, but
if free space drops below 10% of allocation, RDS storage autoscaling grows
the allocation for good (a permanent cost). So repacks go largest-gain
first, one per window, and only after the C9 WAL and D1 trash gains land if
the margin is short.

### Gates and tests

- C1: a search test on a chunk_points row that still has `display_ct` shows
  the snippet from the body slice (red on main, which reads `display_ct`);
  rollback-compat pair `display-ct-drop` (T3 back to T1).
- C2: `notes_repack_test.exs` grows a `note_bodies` case: the run refuses
  below the disk floor and repacks the second table with its own ledger.
- C5/C8: plan tests still pass with the indexes gone (no test depends on
  them); a `last_idx_scan` re-check on prod one week before the drop.
- C7: DataMigration test: live rows NULLed, tombstones untouched, kill
  switch stops it.

### Prod steps that need Todd's yes

Every repack and REINDEX window (W1 to W3); the `display_ct` drop (T3, floor
raise); C4 decision; C9 setting; C10 snapshot delete.

### Expected gain

C1 ~695 MB + ~230 MB slack; C2 ~750 MB (partly regrows); C3 ~235 MB beyond
what A rebuilds (~430 MB total); C5 ~27 MB; C6 ~45 MB (regrows); C7 ~81 MB;
C8 ~55 MB; C9 up to ~190 MB of WAL. Total ~2.3 GB plus WAL (est), of
which C1, C3, C5, C8, C9 are durable and C2, C6 partly regrow.

## 5. Workstream D: data retention

### D1. Trash purge in prod (engram-infra#2192, revert #2193)

**Problem.** `trash_purge` is built and runs on staging but is off in prod,
so nothing has ever been purged (`notes_trashed_deleted_at`: 0 scans). About
5,550 notes are past their 30-day window (est), ~75 MB of bodies and child
rows; all trash holds ~200 MB of bodies and grows. Each trashed note also
keeps its `note_attrs` (5% of rows), `note_index_state` and `name_terms`
rows.

**Known medium risk: one bad note stalls the batch.** `TrashPurge.purge/2`
maps `purge_one/2` over the batch. An `{:error, _}` from the index delete is
counted as `failed` and the note is retried next run (fine). But an
exception raised inside `HardDelete.strip_trashed/2` crashes the whole job:
the notes after it in the batch are not stripped, Oban retries (3 attempts),
and because discovery is oldest-first, the same note leads the next run, so
the purge can stall for good. A second, smaller stall: one owner with more
than 500 old notes fills the 500-row scan (the `ponytail` comment), so
other owners wait until it drains (~1,000 runs for a 10k-note bulk delete).

**Design.**

- **Per-note isolation, not a silent rescue.** Each note is stripped in its
  own transaction (it already is) and an exception in one is caught at the
  note boundary, logged at error with the note id and reason (no content),
  counted in `trash_purge_failed_total{reason}`, and recorded in a small
  `trash_purge_failures (note_id, attempts, last_reason, next_attempt_at)`
  table. Discovery skips notes whose `next_attempt_at` is in the future
  (backoff 1 h, 6 h, 24 h); after 5 attempts the note is parked and an
  alert fires. The batch always continues. This is a catch with a record
  and an alert, not `rescue _ -> :ok`; the root cause of any parked note is
  fixed by hand.
- **Fair discovery:** a keyset scan by `deleted_at` that skips owners whose
  per-run share is full, bounded to a few pages per run, so one big deleter
  cannot block the rest.
- **#1509 rides here:** the delete path calls
  `IndexCap.backfill_freed_slots/1` once per deleted note (O(notes x cap)).
  Debounce it to one job per user per burst, and mark "parsed to zero
  chunks" notes explicitly so they stop being re-queued forever.

**Release and rollback.** Flip first (Todd's yes; the risk is a stall, not
wrong deletes), isolation in T1. Rollback = merge #2193 (stops further runs
within one 60 s poll). Stripped notes are past their restore window by
design and cannot be restored except from a snapshot.

**Gates.** Staging already passed (`stripped=1 kept=0 failed=0`, 12-12).
Before the flip: confirm S3 version-blob delete on staging (not verified in
#2192). T1 tests: a note whose strip raises does not stop the others (red on
main); a parked note is skipped; one owner with 600 old notes does not
starve another owner (red on main).

**Gain.** ~75 MB now (est), and trash stops growing without bound.

### D2. S3: version blobs and attachment blobs past the window (#1715)

- Version (revision) blobs: `HardDelete` deletes them after commit for a
  stripped note. #1715's other paths remain: vault cleanup and account
  hard-delete must list the revision prefix, and an orphan sweep must
  reconcile both directions (object without row, row without object).
- Attachment blobs: `AttachmentBlobGC` reaps soft-deleted attachment blobs
  hourly past the owner's window. The audit still found 1.26 GB in one
  tenant for attachments trashed over 30 days. First step is read-only: is
  that GC running in prod, are those rows inside a longer plan window, or
  is it failing (Loki `attachment_blob_gc` lines, row states). Fix follows
  the finding.
- Cost: S3 storage, not RDS. Test for #1715: delete a note, then assert its
  S3 revision prefix is empty, not just that the rows are gone.

### D3. Qdrant points for trashed notes and deleted vaults (#2172)

The Postgres half looks clean now: 0 `chunk_points` rows for trashed notes
and 0 soft-deleted vaults or users in the 12-12 sample. The issue's cause
(`PointIds.known/1` counting any `chunks` row as proof of life) went with
R4/R5. Step 1 is a read-only Qdrant count of points whose note is trashed
or whose vault is gone (needs Qdrant access). If non-zero, OrphanSweep
deletes them (its walk is index-only after A5). Then close or narrow #2172.

### D4. Analytics and daily metrics retention (approved 12-03)

- `analytics_events`: 525 MB, ~21.6k rows/day. 90-day raw retention covers
  only `mcp_tool_called` and `mcp_oauth_token_issued`
  (`analytics_events_prune.ex:43`); the token-issued row is no longer
  written (0 in 24 h). Add `surface_active` (21% of daily rows; it has a
  rollup), which is the 12-03 rule "raw events 90 days, rollups kept".
- `user_daily_metrics` (730 days) and `vault_daily_metrics` (180 days): to
  90 days raw plus a monthly rollup, as approved.
- Nothing is old enough to cut until 2027-01-19, so this is a code change
  now with no prod data step. Deletes stay paced and kill-switched.
- Test: the prune deletes a 91-day `surface_active` row and keeps an
  89-day one and every rollup (red on main).

### D5. Events to PostHog (dependency, not in this doc)

The 12-03 logs-and-events redesign (product events leave Postgres for
PostHog, plugin log uploads sampled) replaces D4 and the analytics
partitioning idea in the long run. It is its own design. This effort only
keeps D4 as the stopgap.

### Prod steps that need Todd's yes

D1 flip (#2192); any bulk S3 delete in D2; a large D3 bulk point delete. D4 is covered by the 12-03 approval; listed for
confirmation because `surface_active` was not named then.

## 6. Workstream E: 12-03 scale audit status

| # | Finding | Status | Where |
|---|---|---|---|
| F1 | analytics_events 2-year retention | Partly done (90 d raw for 2 events, token row stopped); open: `surface_active`, PostHog redesign | D4, D5 |
| F2 | chunks + chunk_points + display text | `chunks` done (R5, 0.113.0); `display_ct` open | C1 |
| F3 | Indexing columns on notes, trigger dual write | Open, approved | A9 |
| F4 | WAL volume, `checkpoint_timeout` 300 s | Writers cut by A9, D4; setting **needs Todd** | settings |
| F5 | Derived rows outlive trashed notes | Open, approved 12-03 ("trash drops its index rows"); trash purge covers notes past 30 d | E-F5 below |
| F6 | Daily metrics 730 d | Open, approved | D4 |
| F7 | Jobs that walk every user or note | Open: bloat sweep, TenantScan (A6); budget sweep moves to the counter (A3) | A3, A6 |
| F8 | Two copies of every body | Open, direction approved 12-12 | B |
| F9 | Index waste | Partly open | C3, C5, C8 |
| F10 | Instance class, connections | **Needs Todd** (money). Not needed for the 1 s lines once A lands; revisit if they remain | settings |
| F11 | Hash-partition per-note tables by `user_id` | **Needs Todd** (schema direction). Decide the key now, build before any table nears ~100 GB | later |
| F12 | `usage_meters.embed_day`, `oauth_clients.jwks_uri` scans | Done (migration `20261203110000_index_embed_day_and_jwks_uri_expand`) | none |
| F13 | XID age | Open: Grafana alert on `age(datfrozenxid)` over 500M | E-F13 below |

Carried from older audits, still open: per-row NOTIFY triggers on 14 tables
(10-20 #14), the unbounded vault-delete transaction (10-20 #10), and the
metrics exporter's own queries (150 + 117 s/week, the #2 and #4 statements:
the lever is the scrape interval).

**E-F5, derived rows of trashed notes.** When a note is trashed, delete
its `note_attrs`, `name_terms` and `note_index_state` rows; rebuild them on
restore (they are derived). Two releases: T2 ships the rebuild-on-restore
(a restore with missing rows rebuilds them; harmless while rows still
exist), T3 starts deleting at trash time (floor raised to T2, because a
release below T2 restores a note without rebuilding its rows). Test: trash,
restore, and the note is found by name and field search again (red on main
once deletion is on). Gain: 10-25% of those tables (est).

**E-F13.** A Grafana alert, no code. S.

### Location and re-embed items (#2523 remainder, #2655, #2656, #2822)

These cost Voyage tokens (paid embedding calls) or rename latency more than
DB bytes, so they sit in this effort only where they touch the schema:

- **#2523 (p0.5) remainder:** the DB part is C7 (path columns on live rows,
  `folder_*` readers onto `folder_ref_id`, the `notes_folder*` indexes). Step
  0 of C7 is a fresh inventory of which `path_*`/`folder_*` readers remain on
  main, because the issue's S6 table is from 11-17.
- **#2655 and #2656** (title, heading and link-target text in the embedded
  prefix re-embed whole sections): change the dense fingerprint only after
  the retrieval comparison the issues ask for. Any prefix change is a
  one-time re-embed of every note behind a version stamp with self-heal; its
  Voyage cost needs Todd's yes with a number.
- **#2822** (agent renames embed after 30 s, no settle): gated on the
  `rename_embed_tokens_total{deferred="false"}` share of index tokens; the
  fix changes agent search freshness, a product call.

## 7. Workstream F: rules for every step

1. **Rust first** for CPU-bound pure code (`docs/context/native-nifs.md`):
   B's text projection is a NIF with golden tests; no Elixir or TS copy of
   the projection next to it.
2. **Constant-time rule:** every change states its per-operation cost and
   what it scales with (sections 2 and 3). No new O(vault) or O(note count)
   work on a hot path; batch jobs are paced and keyset-paged.
3. **Prod steps:** every destructive or irreversible prod step (column drop,
   repack, REINDEX window, bulk delete, flag that deletes data, setting
   change) has a manual RDS snapshot taken and verified `available`, a
   reviewed plan, and Todd's explicit yes. Additive releases (new indexes,
   code) ride the normal release yes; their rollback is a redeploy plus
   `DROP INDEX`, with RDS automated backups (7-day PITR) as the net.
4. **Expand / contract:** never switch reads and stop writes in one release
   (`docs/context/migrate-data-rollback-trap.md`). Each contract release
   raises the floor to the release that stopped reading the thing it drops,
   with a `priv/release_floor_contains` line and a `floor_test.exs` case.
5. **Rollback-compat CI:** each contract release adds a
   `ci/rollback-compat/<name>` pair (as `chunks-drop` did) run against the
   new floor target before merge.
6. **Floor raises** are Todd's decision; each waits for the previous
   release's 48 h clean watch.
7. **Index builds** use `BoundedIndexBuild` (CONCURRENTLY, fail loudly,
   invalid index cleaned up); primary-key swaps use `BootStep.exclusive/5`
   with a short lock timeout and retries, in the 23:00 to 04:00 UTC window.
8. **No heavy local runs:** benches, plan tests and suites run on CI or
   staging.
9. **No note text or user identifiers** in logs, reports, benches or audit
   output: counts, sizes and hashes only.

## 8. Not measured (settle before the step that needs it)

- Fleet-wide reconcile dead weight (A1): 14,070 of 32,945 entries in 3
  tenants; the rest needs one count as the maintenance role.
- Maintenance-role plans for A1 and A5 (reasoned from code, not EXPLAIN).
- The new 0.113.0 budget sweep form (A3): first run 12-13 10:02.
- Exact TOAST slack and index bloat (C2, C3): `pgstattuple` is not installed.
- Which vault each slow head walk hit (A2): the slow log has no parameters.
- Decode cost and drift (B0): not measured at all yet.
- Qdrant leftovers (D3) and S3 attachment blobs past 30 days (D2).
- Whether RDS PITR needs `wal_keep_size` (C9).
