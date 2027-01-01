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
retirement) into one effort with seven workstreams:

- **A. Slow queries:** fix the 1 s+ lines (index and query changes).
- **B. Store each note body once:** keep the CRDT state, derive the text.
- **C. Storage cleanup:** dead columns, bloated tables and indexes.
- **D. Data retention:** trash purge, S3 and Qdrant leftovers, analytics.
- **E. 1M-user items** from the 12-03 audit, each marked done, open or
  needs Todd.
- **F. Rules** every step follows.
- **G. Old code cleanup:** delete the code, flags and tests the SQL rework
  left behind (section 8).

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
| A3 | Covering UNIQUE index `chunk_points (note_id, position) INCLUDE (user_id, token_count, char_end)`; old `chunk_points_note_id_position_index` dropped one release later. It must stay unique: the old index is unique (migration `20261021170000`) and the `chunk_points` insert (`indexing.ex:1369`) has no `on_conflict`, so it is the only guard against a duplicate position. The exact recount in `points_budget_ok?/5` stays: it runs only when the counter refuses a note (a user at the cap), and it exists because a refusal floors the note and drops its dense vectors, so "a counter drifted too high must never act" (`indexing.ex:928-949`, `point_count/2` doc). One tenant's counter matching today is not proof it never drifts. With the covering index that recount is ~0.3 s (est) inside an Oban job, which is enough | migration |
| A4 | Covering unique index `name_terms (vault_id, dim, ref_kind, ref_id) INCLUDE (user_id)`; next release swaps the primary key onto it (`ADD CONSTRAINT ... PRIMARY KEY USING INDEX`) and the old key goes | migration |
| A5 | Covering unique index `chunk_points (point_id) INCLUDE (note_id, user_id)`; next release swaps `chunk_points_pkey` onto it. `chunk_points_with_display_index` (74 MB, 0 scans since 11-02) is NOT dropped here: it has 0 scans only because no DEK rotation ran since 11-02. It serves the rotation's `display_ct` re-key walk (`IdWindows` narrow, `backfill/id_windows.ex:103-104`, `user_dek_rotation.ex:1309`), which C1 keeps until the column goes; without it a rotation reads every point row of the user (240k heap rows for the biggest tenant). It goes with the column (C1) | migration |
| A6 | DailySnapshot: `count()` instead of `count(x.id)` (index-only plan: cost 1,760 vs 408). CrdtBloatSweep: rolling id window per run instead of the whole table (12-03 F7). `TenantScan.user_ids/0`: keyset pages instead of one list of every user | code |
| A7 | Attribute the 1.74M weekly `SET statement_timeout` calls first. The tenant path already folds the bounds into its `set_config` round trip (`repo.ex:406`, `@request_bounds`), and no app code on that path issues a `SET statement_timeout`, so the source is something else (a dependency, a pool callback, the exporter). Fix it where it is once found; no tenant-path change | investigation, then code |
| A8 | `ALTER TABLE notes SET (fillfactor = 70)` (metadata only; applies to new pages, fully after the next `notes` repack). No separate W1 `notes` repack: W3 repacks `notes` anyway for the A9/C7 columns, and A9 removes ~115k of the ~153k weekly `notes` updates, so the HOT need changes before then. One `notes` repack instead of two saves a window and a full `notes` copy plus its WAL. Re-measure the HOT ratio after T3 and before W3 to decide whether 70 is still right | migration (applied by the W3 repack) |
| A9 | Move embed bookkeeping off `notes` (12-03 F3, approved 12-03): writers update only `note_index_state`, the reconcile index moves there, the 19 columns go and the `notes_sync_index_state` trigger is narrowed. Three releases (readers plus explicit dual write, then write stop plus trigger narrowing, then column contract). The full trigger must go in the SAME release as the write stop: it fires on `UPDATE OF ... deleted_at, vault_id, kind` and on INSERT with `overwrite = true` (migration `20261103130000`), so with notes columns no longer written, every trash, restore or vault move would copy the stale notes values over the fresh `note_index_state` row (stale `embed_hash` means a paid re-embed, a stale park or tier means wrong reconcile). The same trigger is also the ONLY writer of `note_index_state.note_live`, `vault_id` and `user_id` (and seeds `content_bytes`, `state_bytes`, `has_state` on insert); `ReconcileEmbeddings` (`reconcile_embeddings.ex:1097-1106`), `CrdtCompact` (`crdt_compact.ex:93`) and `CrdtBloatSweep` (`crdt_bloat_sweep.ex:351`) filter on `note_live`. So T3 does not drop it outright: it replaces it with a narrowed trigger that fires only on INSERT and `UPDATE OF deleted_at, vault_id, user_id` and writes only `note_live`, `vault_id`, `user_id` (plus the insert-time size seed), never a bookkeeping column. The narrowed trigger has no stale value to copy, and a rollback to T2 (which relies on the trigger for liveness) stays correct. Without it every trash stays `note_live = true` (reconcile re-embeds trashed notes, paid) and every restore stays false (the note is never reconciled again) | code, 3 releases |

Cost per operation after the change (constant-time rule, section 7):

- A1: O(truly due notes), not O(every keyword-only note).
- A2: O(cold notes), not O(notes in the vault).
- A3: per embed check O(1) (one counter row); the exact recount, only when
  the counter refuses, O(points of one user) from index pages only.
- A4: O(postings read, capped at 2,000) index pages, no table reads.
- A5: O(points) but sequential index pages, daily.

Why `INCLUDE (user_id)` works under RLS: the policy is `user_id = (SELECT
current_setting(...))`, a plain uuid equality against an InitPlan parameter,
and `uuid_eq` is leakproof, so Postgres can check it on the index entry
(`docs/context/rls-leakproof-index-quals.md`). The plan tests must prove it
as `engram_app` under RLS, not as the maintenance role.

Index cost: +~35 MB (name_terms) and +~27 to 60 MB (chunk_points), less the
old indexes they replace (the 74 MB display index goes later, with C1). The rebuilt indexes
start unbloated, so A3 to A5 also do the REINDEX work of section 4 for
`name_terms_pkey` (~65 MB of bloat) and the two chunk_points indexes
(~100 MB).

### Release sequence and rollback floor

- Expand (T1): A1, A3, A4, A5 new indexes; A2, A6 code (A7 once its source
  is found); A8 setting. All additive. A rollback to 0.113.0 keeps working
  (an extra index is ignored). No floor raise.
- Contract (T2): drop `notes_reconcile_due_v2`, old chunk_points and
  name_terms indexes, swap the two primary keys. Each swap is
  `DROP CONSTRAINT` plus `ADD CONSTRAINT <same name> PRIMARY KEY USING INDEX`
  in one `ALTER` (ACCESS EXCLUSIVE, `BootStep.exclusive/5`, rule F7). Before
  it, check the key columns are already NOT NULL outside the old key
  (`name_terms` declares them; `chunk_points.point_id` is NOT NULL only
  through `primary_key: true`): if not, add and validate a
  `CHECK (point_id IS NOT NULL) NOT VALID` first, or the swap scans the
  1.2 GB heap under that lock. A rollback to T1 is fine (T1 code reads
  through the new indexes). A rollback below T1 runs correctly but slower
  (Postgres picks another plan), so no floor raise is needed for
  correctness; the plan still holds the floor at T1 from T3 on for other
  reasons.
- A9 (F3): T2 readers read `note_index_state` and T2 writers write both
  `notes` and `note_index_state` explicitly (not through the trigger); T3
  writers write only `note_index_state` and T3 replaces the
  `notes_sync_index_state` trigger with the narrowed liveness trigger (A9
  row) in the same release (floor raised to T2, because 0.113.0 reads the
  notes columns; T2 writes the bookkeeping into `note_index_state` itself and
  the narrowed trigger still keeps `note_live`/`vault_id`, so a rollback to
  T2 stays correct); T4 drops the columns (floor raised to T3).
  Rollback-compat pair `index-state-write-stop` (T3 back to T2: trash,
  restore and move a note, then assert `note_index_state` still holds the
  T3 bookkeeping values AND tracks `note_live` and `vault_id`).

### Gates and tests (each fails on main, passes with the change)

- Plan tests in the existing style (`test/engram/*_plan_test.exs`,
  `QueryPlan.fresh!`): as `engram_app` under RLS on a seeded big vault,
  A3 and A4 assert `Index Only Scan` with heap fetches bounded; A1 asserts
  `notes_reconcile_due_v3` and that floor-tier notes are not in it; A5
  asserts an index-only walk.
- A2: a test seeds a vault with 1 cold note among 1,000 and asserts the job
  reads only the cold id (query counter), red on main.
- A3: a test inserts a duplicate `(note_id, position)` after the old index
  is dropped and asserts a unique violation.
- A6: plan test for the `count()` shape; CrdtBloatSweep window test.
- A7: written once the source is attributed.
- A9: a test writes a note's embed state on T3 code, trashes and restores
  it, and asserts `note_index_state` keeps the written values (red while the
  full trigger still exists after the write stop) and that `note_live` is
  false after the trash and true after the restore (red if the trigger is
  dropped instead of narrowed).
- Prod check after each release: the slow log (`log_min_duration_statement`
  1000) shows 0 lines for each fixed shape for 7 days; Performance Insights
  `IO:DataFileRead` load down.

### Prod steps that need Todd's yes

- Each release (normal release yes).
- The `notes` repack that makes fillfactor 70 take full effect (data
  window W3, together with the A9/C7 column contract).

### Expected gain

- A1: 4.1 s to under 50 ms (est) per 3-hourly run; ~25% of all slow lines.
- A2: 2 to 11 s to under 20 ms hourly.
- A3: 10 to 14 s to ~0.3 s (est); ends the user-facing embed stall.
- A4: cold name search 1.2 s to under 20 ms (1,894 to ~15 buffers per term).
- A5: ~60 s to ~6 s per daily run (est); 418 s/week off the top statement.
- A6: DailySnapshot ~20 s to ~5 s nightly (est); bloat sweep bounded.
- A7: not known until the `SET statement_timeout` source is attributed.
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
   `crdt_text(state, tail, kind)` (state may be nil, tail is the
   `crdt_update_log` updates, item 2): Yjs update bytes in, the projected
   note text out, byte for byte what `CrdtBridge.project_doc/1` returns today
   (frontmatter map projected by `Frontmatter.project/4` plus body, the raw
   frontmatter fallback, canvas notes through the canvas projection). Today
   that projection is Yex (already Rust) plus Elixir frontmatter code; the
   port moves the whole projection into Rust so a read is one call with no
   `Yex.Doc` resource and no per-key round trips (Rust-first rule,
   `docs/context/native-nifs.md`). The room's checkpoint projection
   (`CrdtBridge.project/2`) then calls the same NIF on its encoded state, so
   the Elixir projection does not stay next to the Rust one. Golden tests pin byte identity against
   the Elixir projection, because `content_hash` must not move (a moved hash
   means a paid re-embed).
2. **Reuse the existing choke points, no new reader function.** The text
   already has one decrypt point and one "current text" rule; the derive goes
   there, not into a new `NoteBody` function next to them:
   - `Crypto.decrypt_note_content/2` (`crypto.ex:713`, reached through
     `Crypto.maybe_decrypt_note_fields/2` and `maybe_decrypt_note_body/2`):
     every reader that loads `content_ciphertext` through
     `NoteBody.note_fields/0` or `select_note/2` and decrypts it. Readers
     reach the body this way, not by naming the column, so grepping
     `content_ciphertext` (14 modules) undercounts them. The selected field
     list changes too: `NoteBody.without_crdt/0` (`notes.ex:90`, the sync
     and batch pages, DEK rotation) exists to NOT load the state, and must
     load it after the switch.
   - `Notes.current_text/3` and `authoritative_content/3` (`notes.ex:5074-5100`):
     the rule "state plus the `crdt_update_log` tail when there is a tail,
     else the stored body". The derive must keep it: a note's newest text
     can sit in the tail with `crdt_ct` NULL (a genesis insert writes
     `content: ""` and the body lives in the tail, `notes.ex:7582` comment,
     #1339; `BackfillCrdtState` never seeds such a note by design). The NIF
     therefore takes `(state | nil, tail updates, kind)`.
   Readers that do not go through those two and need their own change:
   - SQL byte reads of `content_ct`: `NoteBody.byte_length(:content)` in the
     MCP/sync page byte budget (`budget_cut_rows`, `notes.ex:7746`,
     `notes.ex:7947`) and `DataMigrations.NoteSizes` (`note_sizes.ex:59`);
     `field_expr(:content_*)` and `@drift_sql` in `note_body.ex`.
   - Search hit display (`Notes.search_hits_by_qdrant_points/2`,
     `notes.ex:217-444`): it decrypts every hit note's content to re-derive
     its chunks, and after C1 every big-note hit takes that path. After B
     every search decodes the state of each hit note.
   - `Revisions.copy_of/1` (`revisions.ex:256`) copies the content
     ciphertext byte for byte into the version outbox, and
     `Revisions.has_content?/1` plus `CrdtCheckpoint.had_text?/3`
     (`crdt_checkpoint.ex:549`) treat a NULL `content_ciphertext` as "no
     text". After B3 every recorded write would silently skip its version.
     History must encrypt the derived text instead (one more encrypt per
     recorded write), with a test that a write after the stop records a
     version.
   - Export (`accounts/export/streamer.ex:150-181`) loads every note's
     content ciphertext with one `Repo.all` and ships it undecrypted. After
     B it must decode states, so it needs a payload decision and paging
     first; the bench row below compares against that.
   - Crypto maintenance on the column: `UserDekRotation` (`:1247`, `:1413`,
     `:1530`, `:2194`), `ReencodeEnvelopes` (`:612`), `AadRebind` (`:240`,
     `:292`) must skip a NULL `content_ct` from B3 and stop naming it before
     B4.
3. **Workers without a CRDT room.** EmbedNote, export and sync pull do not
   open a room today; they read the stored row. They keep doing that: the
   derive reads `crdt_ct` and the tail from the same statement, so no room
   is started. `content_ct` and `crdt_ct` are written together by
   `NoteBody.put!/2` at each markdown or canvas checkpoint (to be verified by
   the drift audit, B0).
4. **Only projectable notes.** `CrdtBridge.projectable?/1` is true for
   `.md` and `.canvas` paths only. Every other text type is `:text` shaped
   but non-projectable: its checkpoint is structural and writes only
   `crdt_ct`, never `content_ct` (`crdt_checkpoint.ex:659-672`), so for those
   notes the stored text is NOT the doc's projection. They keep `content_ct`
   (or become projectable first, a separate change). The kind comes from the
   path, which is encrypted or keyless on live rows, so B1 also stores or
   derives the kind without decrypting the path per read. B0 counts live
   notes and bytes by kind.
5. **Writers.** Stop writing `content_ct` for projectable notes.
   `content_hash` stays a column, computed by the writer from the text it
   already holds. The text size must move with it: the `note_bodies_sizes`
   trigger computes `content_bytes` from `content_ct`
   (migration `20261103130000`), and `note_index_state.content_bytes`,
   CrdtBloatSweep's ratio and the page byte budget read it. With
   `content_ct` NULL every saved note would read 0 bytes, so the page
   budget would stop cutting (500 rows of up to 10 MB in one MCP or sync
   page on a 2 GiB task). B1 has the writer pass the text byte size and the
   trigger keep it when `content_ct` is NULL; B2 moves the budget reads from
   `byte_length(:content)` to that column.
6. **Notes with NULL `crdt_ct`.** Legal with a tail (above). The blank risk
   is a live projectable note with NULL `crdt_ct`, no tail and non-empty
   `content_ct` (legacy, never seeded). Gate: 0 such rows before the read
   switch on SaaS, and the B4 drop checks it again on every install (below).
   The SaaS gate does not cover self-host: B2 flips the CODE default on, and
   a self-host that jumps to B2 or B3 serves traffic while
   `CrdtStateSeed`/`BackfillCrdtState` (an async Oban walk) is still seeding
   its legacy notes, so those notes would read blank for hours. The derive
   therefore keeps today's arm from `Notes.current_text/3` (`notes.ex:5092-5103`,
   "a row with no state always has its body decrypted"): NULL state and no
   tail decrypts `content_ct`, from B1 until B4. Only B4's ledger check
   retires that arm. Test: on B3 code with the flag file absent, a live
   projectable note with NULL state, no tail and a stored body reads its
   body, not "" (red without the fallback arm).
   `CrdtCheckpoint.ensure_projection_safe/3` (`crdt_checkpoint.ex:636`) keys
   on a NULL state, not on `content_ct`, so it needs no rework.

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
  | Search hit display (one search at the hit cap, every hit note decoded) | decrypt + chunk per hit note | p99 under 20 ms per search |
  | Export | one `Repo.all`, ciphertext shipped undecrypted (no decode at all) | decided after the export payload decision |

  Also measured: peak native memory per decode, with a pass line (peak
  under 4x the state size, and the 10 MB bucket under 200 MB, because the
  tasks are 0.5 vCPU and 2 GiB), and CPU seconds per day at today's read
  volume (from PromEx read counts).

  A synthetic corpus does not hold real edit histories (66 prod notes carry
  1,000 to 2,500 client ids), so the CI/staging bench is only the first
  filter. The gate is the prod drift audit below, which decodes every note
  anyway: it also records decode time and peak memory per size bucket and
  per client-id bucket, and the thresholds above are checked against those
  prod numbers.
- **Drift audit:** a read-only maintenance job, run on staging and then on
  prod with Todd's yes, that decodes every projectable note's state plus its
  tail and compares the hash of the derived text with the hash of
  `content_ct` (for a note with a tail the stored body is behind by design,
  so it compares state-only text against `content_ct` and counts the tail
  notes separately). It reports counts by kind and size bucket only, plus
  the count of live notes with NULL state, no tail and non-empty content. Pass: 0 mismatches. Any mismatch is root-caused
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
| B1 (T2) | NIF + the derive inside the existing choke points + shadow compare (flag `body_from_state`, default off; shadow on). Writer passes the text size (item 5). `content_ct` still read and written | unchanged |
| B2 (T3) | Read switch: readers derive text (flag on in infra, and the CODE default flips to on in this release). Budget reads move to the size column. `content_ct` still written, so a rollback to B1 is safe | unchanged |
| B3 (T4) | Write stop: new saves of projectable notes write `content_ct` NULL. The derive is hard-wired: the flag is removed from `service_flags/schema.json` and no longer read | raised to B2 (releases below B2 read `content_ct`) |
| B4 (T5) | Drop `content_ct`; repack `note_bodies` | raised to B3 (B2 still selects the column) |

Flag `body_from_state` off at B2 flips readers back to `content_ct` with no
deploy. After B3 the flag can no longer go off for rows saved since B3, so
B3 waits for a 7-day clean B2, and B2's code default is on: a rollback from
B3 to B2, a lost flags file or a self-host install with no flags file must
not read the NULL column. The rollback-compat run for B3 to B2 runs B2 with
no flags file.

**Deviations, decided 2026-12-21 (#3038), over the B3 row and the NULL
wording above:**

- **A marker, not NULL.** B3 writes a 13-byte marker where the ciphertext
  would be (`Engram.Notes.BodyStamp`, its one definition). 0.119.0 (B2)
  reads a NULL body as "not loaded" and shows a blank note, even with
  `body_from_state` on. It cannot decrypt the marker, so with the flag off
  it returns an error, and with it on it derives the right text. The marker
  is shorter than the 16-byte AEAD tag, so no real body can be taken for one.
- **The derive stays behind `body_from_state`**, and the write stop has its
  own switch, `body_write_stop` (default off, no effect unless
  `body_from_state` is on). Rows with a marker read from the state whatever
  the flags say.
- **Rollback floor: B3's own release, not B2.** Raise it before
  `body_write_stop` is turned on. On B2 a DEK rotation raises on a marked
  row and version history skips it.
- **One more audit gate for B3 and B4:** `tail_only` is 0, or every such note
  is explained. Those notes have no CRDT state to compare, so the other counts
  pass while a body exists only in `content_ct`.

**B4 is not a drop (decided 2027-01-01, #3039).** The column stays for notes
whose text the state cannot carry (item 4, and canvases that are not one). Old
full copies become markers by `body_stamp_backfill`, then the repack. The next
paragraph applies only if a drop is ever taken up again.

The B4 drop does not trust the prod audit alone: self-host installs jump
releases and never run it. The drop migration runs a ledger check on that
install first (0 live projectable notes with NULL `crdt_ct`, no tail and a
non-empty `content_ct`) and refuses to drop otherwise.

### Gates and tests

- Golden byte-identity: every fixture note (markdown, frontmatter edge
  cases, canvas, empty, 10 MB, CJK, CRLF) projects identically through the
  NIF and through `CrdtBridge.project_doc/1`; red until the NIF exists.
- A property test with random edit sequences on a Yex doc: NIF text equals
  `project_doc` after every step.
- Tail test: a genesis note (NULL state, body only in the tail) reads its
  full text through the derive.
- Non-projectable test: a `.txt` note edited through a room keeps serving
  its stored text, not a projection.
- Size test: after the write stop a saved note keeps a non-zero
  `content_bytes`, and the page byte budget still cuts a page of large
  notes.
- History test: with recording on, a write after the write stop records a
  version (red without the history change).
- Drop guard test: the B4 migration refuses on a database holding one
  NULL-state, no-tail note with content.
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
| C1 | `chunk_points.display_ct`: second encrypted text copy for old big-note chunks, writes stopped 12-03, still read | ~620 MB column (est, 643k rows) + 74 MB index + ~230 MB heap slack | Stop the reads (search snippets come from body slices, the `slice_sum` path exists); keep the DEK re-key of the column while any rollback target reads it, so a rollback still reads valid ciphertext. Before the drop one release must stop NAMING the column at all: `field :display_ct` in `ChunkPoint` (`chunk_point.ex:34`) makes every struct select of `chunk_points` (search hits, rotation, orphan sweep) fail once the column is gone, the same reason 0.113.0 cannot survive the drop. So: T1 stops the reads; T3 (floor T2, no reader left above the floor) removes the schema field, the re-key and the `IdWindows` narrow; T4 (floor T3) drops the column and `chunk_points_with_display_index`; then repack `chunk_points`. Verify in T1 that rows holding `display_ct` also hold `slice_sum` (`Notes.slices?/2` needs it), else they show no snippet until re-indexed. No NULL backfill: the repack after the drop reclaims the bytes in one pass |
| C2 | `note_bodies` TOAST slack | ~750 MB est (range 600-900): 4,005 MB on disk vs ~3,010 MB payload | Extend `Engram.Release.NotesRepack` from one table to a table list (same flag-gated, disk-floored run, one ledger per table). Repack now; repack again after B4 |
| C3 | Index bloat | ~430 MB est | `REINDEX INDEX CONCURRENTLY`, one index at a time, in a quiet window: `note_attrs_vault_id_key_id_h_index` (~95 MB), `note_links_pkey` (~70), `note_links_source_note_id_position_index` (~55), `note_attrs_pkey` (~15). `name_terms_pkey` and the chunk_points indexes are rebuilt by A3 to A5 instead. Optional: replace `note_links_pkey` (surrogate `id`) with `(source_note_id, position)`, already unique, after an `id` reader check (12-03 F9g, ~98 MB) |
| C4 | Date-sort indexes `notes_eff_updated_live`, `notes_eff_created_live` | 66 MB, 56 scans in 41 days | Keep unless Todd agrees the sort-by-date listing can use `notes_recent_index` or an in-memory sort capped per page. Product call |
| C5 | Empty indexes `note_links_link_keys_stale_index` (21.6 MB, 0 entries), `attachments_link_keys_stale_index` (6.5 MB, 423 entries) | ~27 MB | Drop if no writer can still mark keys stale (check `links.ex:1402`); otherwise REINDEX, which shrinks them to a few pages |
| C6 | `embedding_cache_pkey` | 47 MB for 15.5k rows | Add to the daily `Oban.Reindexer` list (it already reindexes `oban_jobs`); the table churns 1.96M rows, so a one-off would regrow |
| C7 | `notes` legacy path/folder columns on live rows (#2523 remainder) and trigger-only columns (`tag_ids`, `content_digest`, `parse_code`, `link_keys_v`, `basename_id`) | ~66 MB + ~15 MB est | Path: a paced DataMigration NULLs `path_*` on live rows only (tombstones keep their path, the shape CHECK requires it); `folder_*`/`folder_id` readers move to `folder_ref_id`; then drop `notes_folder*`. Trigger-only columns leave the trigger and schema in A9's contract release |
| C8 | Redundant indexes | ~55 MB | One CONCURRENTLY migration: put the INCLUDE of `folders_live_name_ids` on the unique `folders_live_name`, drop the copy; drop `attachments_name_key_live` (8 scans), `vault_daily_metrics_user_id_index`, and `notes_user_id_vault_id_folder_hmac_index` after a 1-week scan re-check |
| C9 | `wal_keep_size` 256 MB with no replicas or slots | ~448 MB of WAL on disk; up to ~190 MB freeable at 64 MB | Set to 64 MB in the RDS parameter group (engram-infra `main/envs/prod/rds.tf`). Gate: AWS doc check that PITR uses archived WAL, not `wal_keep_size` (not verified in two audits) |
| C10 | Manual RDS snapshots (backup storage, not DB disk) | 3 x 20 GB allocated | Delete `pre-r5-drop-chunks` of 12-11 once the 12-12 one is confirmed as the pre-drop copy |

Already done, close or skip: #2402 (notes body ciphertext: notes TOAST is
2 MB, was 2,448 MB), dropped-column residue (~0 MB), tables, functions and
triggers (nothing unused), Oban, client_logs, embedding_cache retention.

### Release sequence and rollback floor

- T1: C1 read stop (code; the column is still re-keyed); C2 repack code
  (table list); C6 Reindexer entry.
- W1 (data window): C2 `note_bodies` repack; C3 REINDEX batch.
- T2: C5, C8 index drops; C7 path NULL DataMigration (kill switch, paced).
- T3 (floor T2): remove `display_ct` from the `ChunkPoint` schema, the
  rotation re-key and the `IdWindows` narrow. Safe because no release at or
  above the floor reads it for display (T1 stopped). The re-key is also what
  re-sums `slice_sum` for envelope rows under the new DEK
  (`user_dek_rotation.ex:1324-1329`); `sweep_slice_sums` skips them
  (`is_nil(c.display_ct)`, `:1375`). So T3 must widen `sweep_slice_sums` to
  every row in the same change, or after any DEK rotation those rows keep a
  `slice_sum` keyed by the retired DEK, `display_text/4` (`notes.ex:459`)
  answers `:stale` and search shows no snippet for them (up to 643k rows).
  Test: rotate a user holding an envelope row on T3 code, then the search
  hit for it shows its snippet (red without the widened sweep).
- T4 (floor T3): drop `display_ct` and `chunk_points_with_display_index`.
  The floor must be a release that does not name the column: T2 still lists
  it in `ChunkPoint`, so a T3 drop with the floor at T2 would break every
  `chunk_points` struct select after a rollback to T2.
- W2 (after T4): `chunk_points` repack.
- T4/W3: notes column contract (A9, C7) and a `notes` repack, which also
  applies the A8 fillfactor.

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
  rollback-compat pair `display-ct-drop` (T4 back to T3).
- C2: `notes_repack_test.exs` grows a `note_bodies` case: the run refuses
  below the disk floor and repacks the second table with its own ledger.
- C5/C8: plan tests still pass with the indexes gone; a `last_idx_scan`
  re-check on prod one week before the drop. `attachments_folder_ref_live`
  stays: migration `20261203110100` kept it on purpose because without it
  the folder-delete release plans the attachments UPDATE on the non-partial
  index (FolderRefReleaseTest, 200 heap fetches instead of 0).
- C7: DataMigration test: live rows NULLed, tombstones untouched, kill
  switch stops it.

### Prod steps that need Todd's yes

Every repack and REINDEX window (W1 to W3); the `display_ct` drop (T4, floor
raise); C4 decision; C9 setting; C10 snapshot delete.

### Expected gain

C1 ~695 MB + ~230 MB slack; C2 ~750 MB (partly regrows); C3 ~235 MB beyond
what A rebuilds (~430 MB total); C5 ~27 MB; C6 ~45 MB (regrows); C7 ~81 MB;
C8 ~53 MB; C9 up to ~190 MB of WAL. Total ~2.3 GB plus WAL (est), of
which C1, C3, C5, C8, C9 are durable and C2, C6 partly regrow.

## 5. Workstream D: data retention

### D1. Trash purge in prod (engram-infra#2192, revert #2193)

**Problem.** `trash_purge` is built and runs on staging but is off in prod,
so nothing has ever been purged (`notes_trashed_deleted_at`: 0 scans). About
5,550 notes are past their 30-day window (est), ~75 MB of bodies and child
rows; all trash holds ~200 MB of bodies and grows. Each trashed note also
keeps its `note_attrs` (5% of rows) and `note_index_state` rows. Its
`name_terms` rows already go at trash time (`NameTerms.on_note_deleted/2`
through `DeleteNoteIndex`, `name_terms.ex:327`), contrary to the audit.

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

- **Per-note isolation through Oban, no new table.** A note whose strip
  raises is handed to its own per-note strip job (unique on the note id)
  instead of failing the batch job. Oban already gives that job attempts,
  backoff, the recorded error and discard after `max_attempts`; the
  discard alerts through the existing Oban discard alerting, and
  `trash_purge_failed_total{reason}` counts it. Discovery skips notes that
  have a live per-note job (the unique key), so one bad note no longer
  leads every run. A separate `trash_purge_failures` ledger would rebuild
  Oban's attempt and backoff bookkeeping, so it is not added. The root
  cause of any discarded note is fixed by hand.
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
main); a note with a live per-note strip job is skipped by discovery; one owner with 600 old notes does not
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

**E-F5, derived rows of trashed notes.** `name_terms` already follow
this rule: the shared delete hook (`DeleteNoteIndex` ->
`NameTerms.on_note_deleted/2`) deletes them at trash and clears the stamp
so a restore rebuilds them. `note_attrs` joins that same hook and the same
stale-stamp rebuild on restore; no second path. `note_index_state` stays:
it is one small row, the notes INSERT/UPDATE trigger re-creates it (A9 narrows that
trigger to liveness and never drops it), and after A9 it is the only copy of the embed state,
so deleting it would make every restore a paid re-embed. Two releases: T2
ships the rebuild-on-restore for `note_attrs` (harmless while rows still
exist), T3 starts deleting them at trash time (floor raised to T2, because
a release below T2 restores a note without rebuilding them). Test: trash,
restore, and the note is found by field search again (red on main once
deletion is on). Gain: ~5% of `note_attrs` (est, the trashed share).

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

## 8. Workstream G: old code cleanup

Todd 12-12: "we need to make sure we are cleaning up all the old code too."
Source: the read-only dead-code audit of 2026-12-12 (backend `origin/main`
0.113.1, plugin 1.43.0, engram-infra `main`). Migration files themselves are
never deleted: old `*_drops.exs` files stay (as a no-op `up` where the code
they call goes away), and ledger names are never reused.

Terms: the **rollback floor** is the oldest release SaaS may roll back to
(`release-v0.111.0` today). A **gate** is a runtime check ("is this ledger
done", "is this release old enough") that picks the old or the new code
path. A **ledger** is the table row that records a data migration or boot
step as done. A **dual read or write** is code that handles both the old and
the new data shape.

### G1. Removable now, no decision needed (about 1,600 lines)

Every item is already constant on SaaS and on self-host, because the
compiled floor (0.111.0) is at or above every gate release. Estimates are
from the audit, not a line count of a finished diff.

| Id | What | Files | Est. lines | Why dead | Must stay | Risk |
|---|---|---|---|---|---|---|
| G1a | Compile-time floor gates `floors?` and `root_writes?`, `floor/0`, the ChunksContract floor check, the `@reads_release` attrs and `reads_release/0`, and the test levers `:write_stop_floors`, `:marker_stop_floors`, `:root_refs_floor` | `folders/write_stop.ex:178-181`, `attachments/write_stop.ex:66-69`, `folders/marker_stop.ex:47-50`, `notes/path_writes.ex:100-103`, `folders/rows.ex:98-118` (plus 7 call sites), `release/notes_path_contract.ex:108-125`, `release/chunks_contract.ex:57`, `config/test.exs:42,57`, floor-case tests in `write_stop_test`, `attachments/write_stop_test`, `marker_stop_test` | lib ~110, tests ~200 | All `@reads_release` values (0.88.0 to 0.111.0) are at or below the compiled floor, and the floor only rises, so these are `true` on every build | `Engram.Release.Floor`, the core cases of `floor_test.exs`, `priv/release_floor_contains` (the merge-time check reads it), `:contract_floors` until G3 flips the suite | low |
| G1b | Fleet reader-level gates: `fleet?` in both write stops, `Location.s5_reads/0`, `Attachments.Location.s6_reads/0`, `NoteName.fleet_ready?`, `Name.writer_level`, and the fleet tests (`backfill_note_names_fleet_test` 151, `backfill_name_terms_fleet_test` 102, fleet cases in the write-stop tests) | `folders/write_stop.ex:186-193`, `attachments/write_stop.ex:79-82`, `notes/location.ex:111`, `attachments/location.ex:53`, `data_migrations/note_name.ex:97-110` | lib ~60, tests ~300 | Every node that can run (at or above the floor, during a rolling deploy or a rollback) already answers the level; the levels are constants 1 and 2 and both shipped below 0.90. A single-node self-host has no peers | `Engram.Cluster.Readiness` (still used by `crypto/compression_gate.ex:99` and `reconcile_note_payloads.ex:480`). The ANSWER functions `Location.s5_reads/0`, `Attachments.Location.s6_reads/0` and `Name.writer_level/0` stay (one line each) until the floor passes the first release without the asking side: every release from the floor (0.111.0) to today asks peers for them over `:erpc`, and `Readiness.peers_report/4` maps `:undef` to `:peer_behind` (`readiness.ex:137`). Deleting them would make an old node in a mixed fleet (rolling deploy, rollback) see the new node as behind and fall back to the O(folder) rename cascade. Delete only the asking side (`fleet?`, `fleet_ready?`) here | low |
| G1c | `folder_ops` service flag | backend `service_config/overrides.ex:91-96,206`; infra `main/envs/prod/service_flags.json:5`, `main/envs/staging-fastraid/service_flags.json:5`, `service_flags/schema.json`, `tests/test_check_service_flags.sh:17,60` | ~12 | No reader in lib. Its own comment says remove once the floor reaches Q2 (0.109.0); the floor is 0.111.0 | `user_channel.ex:57` `features: folder_ops: true` (old plugins read it, `plugin/src/channel.ts:1595`) | low. Order matters: infra first (json and schema), then backend, or the flags loader warns on an unknown key |
| G1d | Infra schema keys with no reader: `name_reads` (appears only in a comment at `notes/location.ex:156`; the real lever is the test-only `:name_reads_ledger`). `chunks_write_stop` and `chunk_points_backfill` are already covered by engram-infra#2195, so G1d only adds `name_reads`. Also the redundant value `path_write_stop: true` in both envs (code default true since before the floor). NOT `notes_name_unique_build: true`: its boot step ships `default: false` (`release/notes_path_expand.ex:124`), so the flag value is what builds the unique index on any env whose ledger is still open (a rebuilt staging, a CI stack seeded from the flags file); it goes only when the code default flips or the step is consolidated (G2a) | infra `service_flags/schema.json:8,16,17`, `service_flags.json:2,3`, `tests/test_check_service_flags.sh:18-19,21-24` | ~14 | No match in backend `lib/` or `config/` | `notes_repack` (the W windows use it), `trash_purge`, `direct_attachments` | low |
| G1e | Plugin old hash-format dual-write: the local-only `syncedHashes` legacy format ("remove after one release cycle") | `plugin/src/main.ts:167,1066-1069,2236-2237`, `sync.ts:4718` `exportHashes` | ~15 now, ~35 with the import later | Written since 2026-03 for one release cycle; nothing reads it back | `importHashes` (`sync.ts:4818`) for one more plugin release | low (worst case is one re-hash) |
| G1f | Rollback-compat pairs whose transition is below the floor: `explicit-folders` 230, `folder-hash-drop` 130, `notes-path-expand` 165, `chunks-removal` 453, `test/scripts/rollback_compat_chunks_removal_test.sh` 192 (and its line in `verify.yml`, "Rollback-compat verdict self-check"), and the default `pair: explicit-folders` in `.github/workflows/rollback-compat.yml:64` | `ci/rollback-compat/*` | ~1,200 | The OLD image now resolves to a release at or above 0.111.0, which no longer writes the shapes these pairs seed. Judged from the seed descriptions; no run proves it | `trash-purge/` (live), the shared scripts (`folder-checks.sh`, `judge-migrations.sh`, `check-jobs.py`, `old-refs.sh`), the root probes `folder-table-ledgers.exs` and `explicit-reads-probe.exs` (`folder-checks.sh:12,54` calls them from `seed_old_flag_era`, which the kept `trash-purge/` and `chunks-drop/` hooks and `test/scripts/rollback_compat_seed_old_test.sh` use), and `chunks-drop/` (180 lines) until the floor passes 0.113, then it goes too (T4) | medium: an archived harness pattern is lost, so keep one pair as the template |

Also in G1: archive (move, do not delete) the context docs for finished
systems, about 720 lines: `docs/context/notes-chunks-hyperopt.md` 587,
`derived-vs-marker-folders.md` 132, the old chunks paragraph in
`rollback-floor.md:10`; update the `folder_ops` row in
`plugin-compat-shims.md`. Keep `data-migrations-ledger.md` and
`fleet-path-only-data-migration-bugs.md` (still true while G2 exists).

Totals: about 180 lib lines, 500 test lines, 1,200 CI pair lines and 25
infra lines.

### G2. Delete the self-host jump path (about 10,000 lines; decided 2026-12-12)

Why it existed: `docs/context/migrations-playbook.md:155-170` promises "no
required ordering of upgrades": a self-hoster can jump from any old release
to the newest and must converge with no operator step. Todd dropped that
promise on 2026-12-12 (option 2 below). Self-host MODE stays; only the
upgrade-from-any-old-release promise goes.
`test/engram/data_migrations/self_host_jump_test.exs` (924 lines) tests it.
`rollback-floor.md:14` says the floor is never read at runtime and does not
limit self-host. So every boot step, rework data migration and ledger-gated
dual read is dead on SaaS (all ledgers are done) but is still the self-host
upgrade path, including fresh installs, which boot in the old shape until
their own ledgers close (`notes/location.ex:310-314`).

| Id | What | Files | Est. lines | Why dead on SaaS | Must stay | Risk |
|---|---|---|---|---|---|---|
| G2a | Boot steps for finished contracts: `folder_hash_drop`, `notes_path_expand`, `notes_path_contract`, `chunks_contract` (incl. the self-host copy path), the `release.ex:328-332` list, 6 `@types` and `@flags` entries in `overrides.ex:156-172`, 6 infra schema keys, and their tests (299, 632, 401, 344) | `release/folder_hash_drop.ex` 85, `notes_path_expand.ex` 212, `notes_path_contract.ex` 176, `chunks_contract.ex` 243 | lib ~720, tests ~1,680, config ~30 | Ledgers closed on SaaS; each costs one cached ledger read per boot | The `BootStep` framework (541 lines; T3c, T4b and T5b reuse it). The `*_drops.exs` migration files stay (no-op `up`). Never reuse ledger names | medium: a self-host that skipped a step keeps dropped columns and indexes, and code that assumes they are gone breaks there |
| G2b | Rework data migrations and their backfill workers: `folder_table` 727, `root_refs` 237, `note_name` 132, `note_name_key` 92, `attachment_name_key` 115, `name_terms` 164, `note_split` 240, workers `backfill_note_names` 515 and `backfill_name_terms` 146, the runner list `workers/data_migrations_runner.ex:32-51`, kill-switch and pace keys (~20 lines plus infra schema keys), tests (`note_name_test` 566, `folder_table_test` 378, `folder_table_lock_test` 225, `root_refs_test` 167, `note_name_key_test` 117, parts of `self_host_jump_test`) | `lib/engram/data_migrations/`, `workers/` | lib ~2,400, tests ~1,900 | Ledgers done on SaaS (the contract steps that need them ran) | `DataMigrationsRunner` and its hourly and `@reboot` crons (`config/config.exs:310-311`; IndexVersions, NoteMeta, CanvasShape and others still use it), the ledger table and rows (audit), `Backfill.*` helpers if other users remain | medium |
| G2c | Ledger- and catalog-gated dual reads and writes: `notes/location.ex` (1,300 lines, est. 400-500 are pre-names branches: `on?`, `names_only?` with 18 call sites, path-key arms, drift fallback, latch), `notes/path_writes.ex` (~140 of 160), `notes/keys.ex` hmac-vs-id switch (~60 of 170), `attachments/write_stop.ex` 83, `folders/marker_stop.ex` 51, marker writers `notes.ex:541-850` and `Rows.ensure_markers` (est. 200-300), 9 `Rows.explicit_reads?` branches, and the test-only ServiceConfig levers read on every call (`:name_reads_ledger`, `:note_name_key_ledger`, `:attachment_name_key_ledger`, `:path_contracted`, `:path_write_gate`). Tests ~2,500 (`path_write_stop_test` 452, `location_read_switch_test` 183, `location_latch_test` 248, `marker_stop_test` 447, `marker_stop_surfaces_test` 155, `non_vault_path_writes_test` 190, half of `explicit_reads_test` 524, e2e `test_102_marker_stop_on.py` 81) | `notes/location.ex`, `notes/path_writes.ex`, `notes/keys.ex`, `notes.ex`, `folders/` | lib est. 1,000-1,300 (not line-audited), tests ~2,500 | In prod every gate is true (`contracted?` is true because the path drop ran, the ledgers are done and the marker stop is on), so the "off" branches never run | Tombstones keep their stored path (`path_writes.ex:9`). `path_*` columns stay until T2d and T4. RLS plan tests (`location_rls_plan_test`, `location_name_lookup_plan_test`) stay green | high: these are the hot read paths (lookup, listing, manifest) |

Totals: about 4,300 lib lines and 6,000 test lines.

**Decided 2026-12-12 (Todd): option 2, self-host mode kept, latest release
only.** Todd wants one code path: simple, DRY, optimized. The "upgrade from
any old release" promise is killed. Self-host MODE stays (he wants to offer
self-host later): DB-stored settings, the no-Paddle billing path and the
self-host image all stay. Self-host is supported on the latest release only;
self-hosters upgrade release by release through each floor.

G2a, G2b and G2c delete whole files: dual reads and writes, rework backfill
workers and data-migration modules, finished boot steps and their tests. They
keep the Ecto migrations themselves, the `BootStep` framework, and everything
self-host mode needs. Each delete still waits for the rollback floor (the
earliest-release column in the plan's G2 table).

Same change set as the first G2 delete (G2 items, not optional):

- G2d: rewrite `migrations-playbook.md:155-170` (the self-host jump promise)
  to plain wording: "self-host supports the latest release; upgrade release
  by release through each floor".
- G2e: delete or replace `self_host_jump_test.exs` (924 lines; the G2b share
  of it is already counted there).

Precondition: before the first G2 delete ships, the backend repo must state
the support policy (latest release only, upgrade release by release) in its
self-host docs (README or the self-host doc), because the repo is still
public.

Not verified: whether any self-host install still sits mid-rework. The
telemetry census can say who is affected by the policy.

### G3. Flip the default test suite to prod's shape

`config/test.exs:21-57` runs `path_contracted false`, `path_write_gate
false`, `contract_floors :hold` and `folder_marker_stop false` (~35 lines).
So the default suite exercises release O's mid-upgrade schema with paths and
markers written, not prod's post-contract schema; only opt-in tests (for
example `manifest_after_contract_test`) run the contracted shape. Flip the
default to prod's shape and keep a small explicit mid-upgrade suite while
G2 exists. Do it in T2, before any G2 delete, so those deletes are tested on
prod's shape. Risk medium: the flip will surface failures; fix them, never
skip them. Gate: the flip PR is green on CI.

### G4. Plugin items not in this effort

- Old-server shims (`api.ts:157-158,296,632-654` version probe for servers
  before 0.59 and its `/health` call per join; `api.ts:872,917` base64
  attachment fallbacks; `channel.ts:956-964` `next_id`; `sync.ts:12554` `seq`
  fallback; ~110-150 lines). Dead on SaaS but live for self-hosted servers
  of any version, because the plugin has no minimum server version. Needs a
  plugin minimum-server decision from Todd. `caps=name_taken`,
  `features.folder_ops` and `attachment_batch_delete_origin` stay.
- Old local-state migrations (`auth-state.ts`, `settings-migrate.ts`,
  `backend-mode.ts`, ~60 lines): keep. They are cheap and protect users who
  skipped releases.

## 9. Not measured (settle before the step that needs it)

- The G2c line counts for `Location` and the marker writers are estimates
  from module docs and call-site counts, not a line-by-line audit.
- No reliable unused-function scan was done (`mix xref` needs a compile).
  Every function in G was checked by hand.
- Prod ledger rows were not queried for G; done-ness comes from the docs.
- The G1f pairs are judged dead from their seed descriptions; no run
  proves it.

- Fleet-wide reconcile dead weight (A1): 14,070 of 32,945 entries in 3
  tenants; the rest needs one count as the maintenance role.
- Maintenance-role plans for A1 and A5 (reasoned from code, not EXPLAIN).
- The new 0.113.0 budget sweep form (A3): first run 12-13 10:02.
- Exact TOAST slack and index bloat (C2, C3): `pgstattuple` is not installed.
- Which vault each slow head walk hit (A2): the slow log has no parameters.
- Decode cost and drift (B0): not measured at all yet.
- Live notes and bytes by kind (B item 4): how many are non-projectable and
  keep `content_ct`.
- The source of the 1.74M weekly `SET statement_timeout` calls (A7).
- Whether `chunk_points` rows holding `display_ct` also hold `slice_sum`
  (C1).
- Qdrant leftovers (D3) and S3 attachment blobs past 30 days (D2).
- Whether RDS PITR needs `wal_keep_size` (C9).
