# Retiring `chunks`, step 3: remove the code (0.108.0), drop the table (0.109.0)

_2026-12-05. Status: HOLD. Step 3a (0.108.0) is coded on `feat/drop-chunks-table`
(draft PR). Step 3b (0.109.0, the drop) is planned here and not coded._

Earlier steps: step 1 (0.106.0) added `chunk_points.context_hmac` and the
`chunk_points_backfill` copy (`Engram.DataMigrations.ChunkPoints`). Step 2
(0.107.0, Engram#2806) moved every reader to `chunk_points` once the copy is
done, and stopped `chunks` writes behind the rollback floor, a kill switch
(`chunks_write_stop`) and a latch (`chunks_write_stopped`). As of today 0.107.0
is merged on main but not tagged (latest tag: release-v0.106.0), and the floor is
release-v0.101.1.

## Why two releases, not one

The drop cannot ship in 0.108.0:

- **Rollback.** 0.107.0 still touches `chunks` unconditionally: the fingerprint
  clears, the DEK re-key, the token-count write after a resparse, and the delete
  of a note's rows when writes are stopped. A rollback from a dropped table to 0.107.0
  would fail those paths. The drop therefore needs the floor at the first release
  that touches `chunks` nowhere on SaaS, which is 0.108.0.
- **Repo rule.** The verify.yml `contract-references` gate fails a `*_drops`
  migration while lib/ still references the dropped table. 0.108.0 keeps the copy
  for self-hosts, so it still references `chunks`.

This is release J then K (folder path hash) and release O then P (notes path
keys): stop the reads and writes, raise the floor, then drop.

## Step 3a: release 0.108.0 (this PR)

Code (`feat/drop-chunks-table`):

- Every chunk row read goes to `chunk_points`: search hits, the reuse read, point
  ids, the point count and avgdl fallbacks, the keyword feed, name terms, the DEK
  rotation's orphan check, OrphanSweep, ReconcileEmbeddings,
  ReconcileNotePayloads, and the `note_index_state` drift check. `ChunkRows` loses
  `source/0`, `table/0`, `points?/0`, `write_chunks?/1`, `floors?/1`,
  `check_twins/2`, `write!/3`. The `chunks_write_stop` flag key goes.
- No request path writes `chunks`. The fingerprint clear, re-key, resparse length
  write and `recount!/2` work on `chunk_points` only. CleanupVault and the trash
  strip no longer delete `chunks` rows: the note's FK cascade does that, and a
  stripped note's leftover rows are ignored by the copy and removed by the drop.
- One install-only write remains. `ChunkRows.retire!/1` deletes the notes'
  `chunks` rows while `ChunkRows.copied?/0` is false, which is when the copy ledger
  is open and 0.107.0's latch is unset (a self-host). It runs on re-index,
  de-index and strip, so the copy never brings back rows a note no longer has. On
  SaaS `copied?/0` is true (cached per node), so it writes nothing and costs no query.
- The copy (`chunk_points_backfill`) is **on by default** (decided by god for
  Todd). It inserts only missing twins of live notes, with `context_hmac` NULL.
  It never touches an existing twin: 0.108.0 clears and re-keys fingerprints on
  `chunk_points` only, so copying a `chunks` fingerprint could bring back one a
  clear removed and reuse a vector for changed text. A NULL means one re-embed on
  the next edit of that chunk. The copy turns itself off once `copied?/0` is true.
- The `Chunk` schema and the `chunks` table stay, for the copy and `retire!/1`.
- Floor: `floor_test.exs` asserts `Floor.at_least?(ChunkRows.reads_release())`
  (release-v0.107.0), and `priv/release_floor_contains` pins Engram#2806's merge
  commit. Both are red until 0.107.0 is tagged and the floor is raised. That red
  is the HOLD.

Self-host: an install that never ran the copy reads `chunk_points` only from
0.108.0 on. Until the copy finishes (default on, about 50k rows an hour), search
misses notes not re-indexed since 2026-10-21. Release notes must say so.

Rollback of 0.108.0: deploy 0.107.0 (at or above the floor). With the latch set,
0.107.0 reads `chunk_points` and finds every row 0.108.0 wrote. The
`chunks_write_stop` flip-back is gone with 0.108.0. To write `chunks` again, roll
back to 0.107.0 and flip it there.

## Step 3b: release 0.109.0, the drop (planned, not coded)

### Preconditions (all must hold before Todd's yes)

1. 0.107.0 and 0.108.0 tagged and running on prod. The floor is raised to
   release-v0.108.0 (a Todd PR), and `priv/release_floor_contains` lists
   0.108.0's merge commit.
2. The latch is set and the copy ledger is done on prod (query V1).
3. No `chunks` writes for 7 days on prod: `n_tup_ins + n_tup_upd + n_tup_del`
   unchanged across two V2 readings 7 days apart (stats reset noted). Any
   increase means a writer survived: stop.
4. No reader left: on the 0.109.0 branch,
   `git grep -nwE 'chunks|Chunk|Engram\.Notes\.Chunk' -- lib priv/repo/*.exs | grep -v migrations/`
   shows only comments, the boot step and its migration file. The CI
   `contract-references` gate passes.
5. Staging ran the boot step on a copy of prod-sized data. Lock wait and
   duration were recorded in the PR.

### Code (0.109.0)

- Delete `Engram.Notes.Chunk`, `Engram.DataMigrations.ChunkPoints` (and its
  registry entry), `ChunkRows.retire!/1` and `copied?/0` with their call sites,
  and the `:chunk_reads_gate` cache. A self-host whose copy never finished keeps
  its `chunks` table: the step below defers and logs a warning each boot.
- New boot step `Engram.Release.ChunksContract`: ledger `chunks_contract` v1,
  flag `chunks_contract` (default on), registered in
  `Engram.Release.boot_steps/0` after `NotesPathContract`. Before any DDL it
  defers (warning, ledger open, boot continues) unless:
  - `Floor.at_least?("release-v0.108.0")` (`:contract_floors` `:hold` in test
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

1. Before merging the 0.109.0 infra bump PR:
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
- Locks: ACCESS EXCLUSIVE on `chunks`. Nothing in 0.108.0 or later reads or
  writes it on SaaS, so it waits only for stray sessions (psql, an analytics
  query). The FK drops briefly lock `notes`, `vaults` and `users`; each is capped
  by the 5 s `lock_timeout` and retried inside the 15 s boot budget, otherwise
  deferred to the next boot.
- Size freed: read it from V4 before the drop (heap plus indexes, likely a few
  hundred MB). RDS storage does not shrink; the space returns to the instance's
  free space.
- Rolling deploy: tasks of 0.108.x still running while a 0.109.0 task boots
  never touch `chunks` on SaaS (`copied?/0` is true), so they are unaffected.

### Rollback

- Before the boot step runs (deferred, or the flag off): an ordinary rollback to
  0.108.x.
- After it runs: **the drop cannot be undone in place.** The code can roll back
  to 0.108.x, which never needs `chunks` on SaaS, so a rollback needs no data.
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

1. Raise the floor to release-v0.107.0 (after 0.107.0 is tagged and live), which
   unblocks 0.108.0.
2. Ship 0.108.0, including the self-host release note about the copy window.
3. Raise the floor to release-v0.108.0 (after 0.108.0 is live).
4. Approve the 0.109.0 PR, the drop. This is irreversible on prod customer data.
5. Take or delegate the RDS snapshot and confirm it is `available` before the
   0.109.0 deploy.
