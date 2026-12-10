# Retiring `chunks`, step 3: remove the code (R4), drop the table (R5)

_2026-12-05, renumbered 2026-12-08. Status: HOLD. Step 3a (release R4, 0.109.0
or later) is coded on `feat/drop-chunks-table` (draft PR Engram#2824). Step 3b
(release R5, the drop) is planned here and not coded._

Earlier steps: step 1 (0.106.0) added `chunk_points.context_hmac` and the
`chunk_points_backfill` copy (`Engram.DataMigrations.ChunkPoints`). Step 2
(0.107.0, Engram#2806) moved every reader to `chunk_points` once the copy is
done or the latch is set, and coded the `chunks` write stop behind the
rollback floor, a kill switch (`chunks_write_stop`) and a latch
(`chunks_write_stopped`).

State on 2026-12-08: prod runs 0.108.0 (3e6a002a4). It was built with the
floor at release-v0.107.1 (Engram#2821), so it never writes `chunks`; it
deletes a note's `chunks` rows on re-index and set the latch on prod at
2026-12-08 23:56:55Z. `priv/release_floor_contains` pins Engram#2806 and
Engram#2826 (the LATERAL counts). R4 ships after R1 (0.108.0) has soaked 24 h
and R2 (folder moves, Engram#2816 and others) has shipped.

## Why two releases, not one

The drop cannot ship with the code removal:

- **Rollback.** 0.107.1 and 0.108.0 still touch `chunks` unconditionally:
  0.107.1 diff-writes it (its build has the floor at 0.101.1), 0.108.0 deletes
  a re-indexed note's rows, and both delete rows in CleanupVault, the trash
  strip and HardDelete, and run the copy. A rollback from a dropped table to
  either would fail those paths. The drop therefore needs the floor at the
  first release that touches `chunks` nowhere on SaaS, which is R4.
- **Repo rule.** The verify.yml `contract-references` gate fails a `*_drops`
  migration while lib/ still references the dropped table. R4 keeps the copy
  for self-hosts, so it still references `chunks`.

This is release J then K (folder path hash) and release O then P (notes path
keys): stop the reads and writes, raise the floor, then drop.

## Step 3a: release R4 (this PR)

Code (`feat/drop-chunks-table`):

- Every chunk row read goes to `chunk_points`: search hits, the reuse read, point
  ids, the point count and avgdl fallbacks, the keyword feed, name terms, the DEK
  rotation's orphan check, OrphanSweep, ReconcileEmbeddings,
  ReconcileNotePayloads, and the `note_index_state` drift check. `ChunkRows` loses
  `source/0`, `table/0`, `points?/0`, `write_chunks?/1`, `floors?/1`,
  `check_twins/2`, `write!/3`. The `chunks_write_stop` flag key goes. The
  LATERAL per-note counts (`ChunkRows.note_count/1`, Engram#2826) stay, on
  `chunk_points` only.
- No request path writes `chunks`. The fingerprint clear, re-key, resparse length
  write and `recount!/2` work on `chunk_points` only. CleanupVault and the trash
  strip no longer delete `chunks` rows: the note's FK cascade does that, and a
  stripped note's leftover rows are ignored by the copy and removed by the drop.
- One install-only write remains. `ChunkRows.retire!/1` deletes the notes'
  `chunks` rows while `ChunkRows.copied?/0` is false, which is when the copy ledger
  is open and the latch is unset (a self-host). It runs on re-index,
  de-index and strip, so the copy never brings back rows a note no longer has. On
  SaaS `copied?/0` is true (cached per node), so it writes nothing and costs no query.
- The copy (`chunk_points_backfill`) is **on by default** (decided by god for
  Todd). It inserts only missing twins of live notes, with `context_hmac` NULL.
  It never touches an existing twin: R4 clears and re-keys fingerprints on
  `chunk_points` only, so copying a `chunks` fingerprint could bring back one a
  clear removed and reuse a vector for changed text. A NULL means one re-embed on
  the next edit of that chunk. The copy turns itself off once `copied?/0` is true.
- The `Chunk` schema and the `chunks` table stay, for the copy and `retire!/1`.
- Floor: no raise. R4 needs every rollback target to read `chunk_points`
  and to need nothing from `chunks`; release-v0.107.1 (on main since
  Engram#2821) is enough. `floor_test.exs` asserts it, and
  `priv/release_floor_contains` pins Engram#2806 and Engram#2826.

Self-host: an install that never ran the copy reads `chunk_points` only from
R4 on. Until the copy finishes (default on, about 50k rows an hour), search
misses notes not re-indexed since 2026-10-21. Release notes must say so.

Rollback of R4 on SaaS: deploy 0.108.0 (or 0.107.1, the floor). With the latch
set, both read `chunk_points` and find every row R4 wrote. Neither needs
`chunks` whole: their reads go through `ChunkRows.source/0`, and 0.107.1's
twin check only counts mismatches (telemetry and one Loki line, expected
noise after a rollback). To write `chunks` again, roll back to 0.107.1 and
flip `chunks_write_stop` there.

Rollback of R4 on a self-host whose copy is still open: the latch is unset,
so 0.107.1 and 0.108.0 read `chunks`, which lacks the rows `retire!/1`
deleted for notes re-indexed under R4. Those notes miss search hits until
their next re-index. No floor fixes this (every rollback target gates the
same way); it is the accepted cost of not latching, since setting the latch
would also stop the copy.

## Step 3b: release R5, the drop (planned, not coded)

_Superseded 2026-12-10 by `2026-12-10-r5-drop-chunks-table.md` (coded on
`feat/r5-drop-chunks-table`): the floor is R4's tag (0.111.0), the boot step
copies an open self-host copy itself, and the flags, snapshot and watch list
are spelled out there. The sketch below is kept for history._

### Preconditions (all must hold before Todd's yes)

1. R4 tagged and running on prod. The floor is raised to R4's release tag
   (a Todd PR), and `priv/release_floor_contains` lists R4's merge commit.
2. The latch is set and the copy ledger is done on prod (query V1).
3. No `chunks` writes for 7 days on prod: `n_tup_ins + n_tup_upd + n_tup_del`
   unchanged across two V2 readings 7 days apart (stats reset noted). Any
   increase means a writer survived: stop.
4. No reader left: on the R5 branch,
   `git grep -nwE 'chunks|Chunk|Engram\.Notes\.Chunk' -- lib priv/repo/*.exs | grep -v migrations/`
   shows only comments, the boot step and its migration file. The CI
   `contract-references` gate passes.
5. Staging ran the boot step on a copy of prod-sized data. Lock wait and
   duration were recorded in the PR.

### Code (R5)

- Delete `Engram.Notes.Chunk`, `Engram.DataMigrations.ChunkPoints` (and its
  registry entry), `ChunkRows.retire!/1` and `copied?/0` with their call sites,
  and the `:chunk_reads_gate` cache. A self-host whose copy never finished keeps
  its `chunks` table: the step below defers and logs a warning each boot.
- New boot step `Engram.Release.ChunksContract`: ledger `chunks_contract` v1,
  flag `chunks_contract` (default on), registered in
  `Engram.Release.boot_steps/0` after `NotesPathContract`. Before any DDL it
  defers (warning, ledger open, boot continues) unless:
  - `Floor.at_least?(<R4's release tag>)` (`:contract_floors` `:hold` in test
    config, as P does);
  - `DataMigrations.done?("chunk_points_backfill", 1)` or
    `done?("chunks_write_stopped", 1)`;
  - no live note has a `chunks` row without a `chunk_points` twin (V3 = 0).
    Otherwise it logs an error line, which is alertable.
- Migration `priv/repo/migrations/<ts>_drop_chunks_table_drops.exs`, `up` a
  no-op, `@statements` read by the step (`BootStep.migration_statements/1`), in
  order:
  1. `ALTER TABLE chunks DROP CONSTRAINT IF EXISTS chunks_note_id_fkey`
  2. `ALTER TABLE chunks DROP CONSTRAINT IF EXISTS chunks_vault_id_fkey`
  3. `ALTER TABLE chunks DROP CONSTRAINT IF EXISTS chunks_user_id_fkey`
  4. `DROP TABLE IF EXISTS chunks` (drops its 6 indexes, primary key, the
     `tenant_isolation_chunks` and `maintenance_all` RLS policies, the
     `chunks_user_vault_stats` extended statistics, the grants and the three
     `chunks_sync_note_counts_*` triggers)
  5. `DROP FUNCTION IF EXISTS chunks_sync_note_counts()`

  No other table has an FK into `chunks` (checked in `priv/` 2026-12-05). The
  FKs go first, one per statement: each takes a lock on a hot parent (`notes`,
  `vaults`, `users`), so each waits at most 5 s under `lock_timeout` and is
  retried (`drop_columns/3`'s pattern). `down` recreates an EMPTY table with
  structure.sql's shape plus later columns, indexes, policies, triggers and
  function. It is a schema restore only: no data comes back.
- Tests: the step defers below the floor, with the ledger open, and with an
  uncopied live row; it runs end to end on a sandbox (`:contract_floors,
  :assume`); after it, `to_regclass('public.chunks') IS NULL`; a rerun is a no-op.

### Snapshot (before the deploy, manual, Todd or his named operator)

1. Before merging the R5 infra bump PR:
   `aws rds create-db-snapshot --db-instance-identifier <prod instance> --db-snapshot-identifier engram-prod-pre-drop-chunks-<yyyymmdd>`
2. Wait until it is `available`:
   `aws rds wait db-snapshot-available --db-snapshot-identifier engram-prod-pre-drop-chunks-<yyyymmdd>`.
   Record its ARN and creation time in the PR.
3. Keep it at least 30 days (manual snapshots do not expire). Delete it later
   only on Todd's say.

Agents have no prod access. This step is a human's.

### Time and lock analysis (about 1.8M rows)

- `DROP TABLE` is a catalog change plus file unlinks at commit. It does not scan
  or rewrite rows, and its WAL is a few records, so its cost does not grow with
  1.8M rows beyond unlinking the files. Expected milliseconds to a second.
  Measure on staging (precondition 5).
- Locks: ACCESS EXCLUSIVE on `chunks`. Nothing in R4 or later reads or
  writes it on SaaS, so it waits only for stray sessions (psql, an analytics
  query). The FK drops briefly lock `notes`, `vaults` and `users`; each is capped
  by the 5 s `lock_timeout` and retried inside the 15 s boot budget, otherwise
  deferred to the next boot.
- Size freed: read it from V4 before the drop (heap plus indexes, likely a few
  hundred MB). RDS storage does not shrink; the space returns to the instance's
  free space.
- Rolling deploy: tasks of R4 still running while an R5 task boots
  never touch `chunks` on SaaS (`copied?/0` is true), so they are unaffected.

### Rollback

- Before the boot step runs (deferred, or the flag off): an ordinary rollback to
  R4.
- After it runs: **the drop cannot be undone in place.** The code can roll back
  to R4, which never needs `chunks` on SaaS, so a rollback needs no data.
  Getting the old rows back means restoring the snapshot to a new instance and
  copying `chunks` across: a manual, Todd-approved incident step. Nothing reads
  those rows today, so we do not expect to need it.

### Verification queries (read-only; run by a human with prod access)

- V1, the gates: `SELECT name, version, completed_at FROM data_migrations WHERE name IN ('chunk_points_backfill','chunks_write_stopped','chunks_contract');`
- V2, writes: `SELECT n_tup_ins, n_tup_upd, n_tup_del, n_live_tup, now() FROM pg_stat_user_tables WHERE relname = 'chunks';`
- V3, coverage (must be 0, run on a replica or off-peak):
  `SELECT count(*) FROM chunks c JOIN notes n ON n.id = c.note_id AND n.kind = 'note' AND n.deleted_at IS NULL WHERE NOT EXISTS (SELECT 1 FROM chunk_points p WHERE p.note_id = c.note_id AND p.position = c.position);`
- V4, size: `SELECT pg_size_pretty(pg_total_relation_size('chunks'));`
- After the deploy: `SELECT to_regclass('public.chunks'), to_regproc('chunks_sync_note_counts');`
  (both NULL), the ledger row `chunks_contract` done, no `chunks_contract deferred`
  or `relation "chunks" does not exist` lines in Loki for 24 h, and search and
  index error rates flat on Grafana.

## What needs Todd

1. Ship R4 (after R1 has soaked 24 h and R2 has shipped), including the
   self-host release note about the copy window. No floor raise first.
2. Raise the floor to R4's release tag (after R4 is live).
3. Approve the R5 PR, the drop. This is irreversible on prod customer data.
4. Take or delegate the RDS snapshot and confirm it is `available` before the
   R5 deploy.
