# Retiring `chunks`, step 3b: drop the table (R5)

_2026-12-10. Status: DRAFT, needs Todd's yes (schema change on live paid
prod). Supersedes "Step 3b" of
`docs/superpowers/plans/2026-12-05-drop-chunks-table.md`; steps 1 to 3a there
stand. Code: branch `feat/r5-drop-chunks-table` (draft, not pushed)._

## Where we are

- R4 (Engram#2824) merged as `64a477f2c` on 2026-12-10. It is not released:
  release PR Engram#2903 (`chore(main): release 0.111.0`) carries it, so R4
  is **release-v0.111.0** once that PR merges.
- Prod runs 0.110.0. The `chunks_write_stopped` latch was set 2026-12-08
  23:56Z. The `chunk_points_backfill` ledger closed 2026-12-05.
- `chunks` on prod, 2026-11-29 audit (workspace
  `docs/context/prod-db-storage-audit-2026-11-29.md`): 752 MB total, 415 MB
  heap, 0 TOAST, 337 MB indexes, about 1.69M rows. Re-check with V4.

## 1. Preconditions and the floor

**Which release first stops touching `chunks`: R4, 0.111.0.** Every release
from the current floor (0.107.1) up to 0.110.0 still deletes `chunks` rows
unconditionally, whatever the latch says: at `release-v0.110.0`,
`lib/engram/indexing.ex:1960` (`Repo.delete_all(from(c in Chunk, ...))` on
de-index), `ChunkRows.write!/3` on index (`indexing.ex:1316`, a no-op only
behind the write stop), the trash strip, CleanupVault and HardDelete. Their
reads go through `ChunkRows.source/0` and are on `chunk_points` once the
latch is set, but any of those deletes raises `relation "chunks" does not
exist` once the table is gone, so every re-index and trash purge would fail.
On R4, `ChunkRows.retire!/1` is the only remaining writer and it runs no
query while `copied?/0` is true (prod: both ledgers done); the copy
(`DataMigrations.ChunkPoints.enabled?/0`) is off for the same reason.

**Floor raise needed: `priv/release_floor` to `release-v0.111.0`**, and
`priv/release_floor_contains` gains
`64a477f2c9fa6088b709fe9e34dad448ff3a3fda ... (Engram#2824)`. In the
style of Engram#2821 it is a `fix(release):` commit with a `floor_test.exs`
case ("the floor covers R4, which neither reads nor writes chunks"). It is
commit `47642b281` on the draft branch. It cannot merge before the tag
exists: `scripts/check_floor_tag_on_main.sh` fails closed on a missing tag.
That is the gate we want.

The boot step enforces the floor at runtime too:
`Engram.Release.ChunksContract.reads_release/0` is `release-v0.111.0`, and
the step defers (warning `chunks_contract floor=... below release-v0.111.0`)
until the compiled floor reaches it. Rollbacks below it are refused by the
deploy-prod `release-floor-gate` and the engram-infra
`bin/check-engram-floor.sh` check (`docs/context/rollback-floor.md`).

**Preconditions, all before Todd's yes on the deploy:**

1. 0.111.0 (R4) live on prod (`/api/health` build_sha), and its watch passed
   for 48 h: no `relation "chunks"` or `chunk_points_backfill` errors in
   Loki, search and index error rates flat, V2 shows zero `chunks` writes.
2. Floor at `release-v0.111.0` on main (the floor commit merged), so every
   rollback target is R4 or later.
3. V1: `chunk_points_backfill` and `chunks_write_stopped` done on prod and on
   staging (staging must close it too, or its boot runs the copy path).
4. V3 = 0 on prod (no live `chunks` row without a twin), run off-peak.
5. V5: no dependent object other than the ones the migration names.
6. The R5 PR green, including `chunks_contract_test.exs`, and the
   rollback-compat pair `chunks-drop` run against `release-v0.111.0`.
7. Staging ran the drop (staging follows main): record
   `chunks_contract done elapsed_ms=` from its boot log and any
   `lock timeout attempt=` lines.
8. Snapshot taken and `available` (section 4).
9. Flags PR A merged (section 5).

## 2. Self-host

A self-host can reach R5 with the copy open: one that never ran R4, or one
that ran 0.107.0 to 0.110.0 and set the latch without copying. The second
case is a gap in R4 today: `ChunkRows.copied?/0` (`lib/engram/indexing/
chunk_rows.ex` at 64a477f2c, lines 75-79) is true on the latch alone, so
R4's copy (`DataMigrations.ChunkPoints.enabled?/0`) never runs there and
notes not re-indexed since 2026-10-21 have no `chunk_points` row.

**Decision taken in the draft: migrate the copy first, inside the drop.**
`ChunksContract` gates the copy on the copy **ledger only**, not the latch:

- Ledger done (SaaS): no copy and no coverage scan (a 1.7M-row anti-join
  does not fit the 15 s boot budget; V3 is the human check instead).
- Ledger open: statement 1 of the drops migration copies up to 5,000
  missing twins of live notes per statement (`FOR UPDATE OF n SKIP
  LOCKED`, the lock order `ChunkRows` documents; `context_hmac` NULL so the
  next edit re-embeds rather than reusing a vector for changed text), as
  many batches as the boot budget allows. Batches walk `chunks` by primary
  key from a cursor (one pass over the table per boot), and each recounts
  its copied notes (`ChunkRows.recount!/2`) in its own transaction, under
  its note locks. Statement 2 checks nothing is left; while something is,
  the drop defers with `chunks_contract copy_left copied=<n>` and the next
  boot continues. Then the step closes the `chunk_points_backfill` ledger
  (R4 reads it in `ChunkRows.copied?/0`; open, a rollback to R4 would
  delete from the dropped table), then the drop.
- Guard: with no maintenance credential, a migrator that FORCE RLS filters
  (not superuser, not BYPASSRLS) would see zero rows in both the copy and
  the check and drop uncopied rows. The step checks
  `row_security_active('public.chunks')` and defers with an error line
  `chunks_contract copy_blind` instead.

Why not "block until the ledger is done": R5 deletes the copy job, so a
blocked install would never finish. Keeping the copy job in R5 means keeping
`Notes.Chunk`, `retire!/1` and `copied?/0` alive for another release.

Release note for self-hosts (needed with R5): the first boot may copy legacy
chunk rows; a `chunks_contract copy_left` warning means restart once more;
search can miss notes not re-indexed since 2026-10-21 until it is done.
Not measured: copy rows per boot on a real install.

## 3. The migration

Expand/contract, release P's pattern (`Engram.Release.NotesPathContract`).

- `priv/repo/migrations/20261210120000_drop_chunks_table_drops.exs`: `up` a
  no-op; `@statements` read by the boot step
  (`BootStep.migration_statements/1`): the self-host copy, the work-left
  probe, then
  `ALTER TABLE IF EXISTS chunks DROP CONSTRAINT IF EXISTS` for
  `chunks_note_id_fkey`, `chunks_vault_id_fkey`, `chunks_user_id_fkey`,
  `DROP TABLE IF EXISTS chunks`, `DROP FUNCTION IF EXISTS
  chunks_sync_note_counts()`. `down` recreates an EMPTY table with R4's
  shape (structure.sql plus `token_count`, `context_hmac`, `member_hmacs`,
  less `created_at` and `idx_chunks_note`), its 4 indexes, RLS
  (`tenant_isolation_chunks`, `maintenance_all`), statistics and the 3
  triggers with their function. Schema only, never data.
- What `DROP TABLE` takes with it: the primary key, the indexes
  `chunks_note_id_position_index`, `chunks_vault_id_index`,
  `idx_chunks_user`, `chunks_qdrant_point_id_index`, both policies, the
  extended statistics `chunks_user_vault_stats`, the grants (engram_app via
  default privileges, engram_maintenance via `prepare_database`), and the
  triggers `chunks_sync_note_counts_{insert,update,delete}`. No other table
  has an FK into `chunks` (V5 rechecks).
- `Engram.Release.ChunksContract`: ledger and flag `chunks_contract`
  (flags-only, default on), registered after `NotesPathContract` in
  `Engram.Release.boot_steps/0`. Never fails boot.
- Code removed (dead on SaaS since R4, and the copy now lives in the step):
  `Engram.Notes.Chunk`, `Engram.DataMigrations.ChunkPoints` (and its runner
  entry), `ChunkRows.retire!/1`, `copied?/0`, `forget_copied/0`,
  `reads_release/0`, the `:chunk_reads_gate` cache, the
  `chunk_points_backfill` flag key, and `chunks` in `Repo.@tenant_tables`
  (a listed table that is gone reads as "RLS inactive" to `TenancyGuard`).
  Tests for the removed behaviour are deleted; fixtures that wrote a dual
  `chunks` row now write `chunk_points` only.
- Reused, not duplicated: the lock-timeout retry moved from
  `NotesPathContract.drop_columns/3` to `BootStep.exclusive/5`; the
  maintenance-pool query moved from `NotesPathExpand.count/2` to
  `BootStep.cross_tenant/2`; the recount is `ChunkRows.recount!/2`.

**Locks and time.** `DROP TABLE` is a catalog change plus file unlinks at
commit: no scan, a few WAL records, expected milliseconds. It needs ACCESS
EXCLUSIVE on `chunks`, which nothing in R4 or later reads, so it waits only
for stray sessions. Each FK drop also locks its parent (`notes`, `vaults`,
`users`) in ACCESS EXCLUSIVE: removing the parent's RI triggers takes that
lock (tablecmds.c, "Must match lock taken by RemoveTriggerById"; a patch to
lower it to SHARE ROW EXCLUSIVE is development-only), so while a drop waits,
reads AND writes of that parent queue behind it. That is why the FKs go
first, one statement each: one hot table per wait. Bounds: the FK drops run
under `lock_timeout = 1s` (`BootStep.short_lock_wait/2`), the table drop
under the session's 5 s; `BootStep.exclusive/5` retries a lock timeout up
to 3 attempts with 250 ms and 500 ms pauses; everything shares the 15 s
boot budget, then defers to the next boot. Worst case per boot: every query
on one parent queues behind a waiting FK drop for up to 1 s per attempt,
3 attempts (`ChunksContractTest` holds `notes` and checks the bound).

**Before the window, read-only (V7):** no transaction older than 1 minute and
no lock on `chunks`. If one exists, wait or postpone; do not kill sessions
without a reason.

**Off-hours window: 23:00 to 04:00 UTC.** From Grafana
(`engram_prom_ex_phoenix_http_request_duration_milliseconds_count` plus
`..._channel_handled_in_..._count`, 1 h rate, 14 days to 2026-12-10
09:00Z): 6 to 12 requests a second from about 07:00 to 17:00 UTC, about 0.8
to 1.5 from 20:00 to 06:00 UTC, with one-off spikes (9.8/s at 02:00 on
11-27). The drop runs at the first R5 task's boot, so the window is when the
release's infra PR merges.

**Rollback-compat.** New pair `ci/rollback-compat/chunks-drop` (R5 rolled
back to R4, the only target at the new floor): R5's boot DDL is exactly the
migration map's lines (`ci/rollback-compat/migration-ddl.txt`, 20261210120000,
object identities not yet confirmed by a run), `chunks`, its function and
every dependent are gone, the ledger is done; then R4 on that schema reads
`copied?` true, runs `retire!/1` with no error, keeps the copy off, reads
RLS as enforced, logs no error line and serves every note over REST.
Dispatch after the 0.111.0 tag:
`gh workflow run rollback-compat.yml -f checks=chunks-drop -f old_ref=targets -f shape=prod`
(input names per the workflow header; not yet run).

**Tests (fail without the change, pass with it):**
`test/engram/release/chunks_contract_test.exs`: the drop removes the table,
function, indexes, policy, triggers and statistics, and closes the ledger
(red on main: they all exist); below the floor it defers; with the copy open
it copies a live note's missing twin with NULL `context_hmac`, skips a
trashed note and an existing twin, recounts, then drops; a half-applied
rerun finishes. Not run locally (no mix on the shared box): CI is the gate.

## 4. Snapshot first, and the rollback story

**Snapshot (a human, before the R5 infra PR merges):**

```bash
gh workflow run prod-rds-manual-snapshot.yml -R engram-app/engram-infra --ref main \
  -f snapshot_suffix=pre-r5-drop-chunks-<yyyymmdd>
```

The workflow (`engram-infra/.github/workflows/prod-rds-manual-snapshot.yml`,
runbook `engram-infra/docs/context/prod-rds-manual-snapshot.md`) refuses an
existing id, creates `engram-prod-manual-pre-r5-drop-chunks-<yyyymmdd>`,
waits until `available` and prints id, status, size, create time and
`encrypted`. The 12-08 run (`engram-prod-manual-pre-floor-0108-20261208`,
run 48185572606) took about 7 minutes.

**Verify before merging the infra PR:** the run is green; its job summary
shows `status: available`, `encrypted: true`, and a create time after the
last pre-deploy V-check; paste the id and create time into the R5 PR. Keep it
30 days, then delete it (runbook) on Todd's say.

**Image rollback, per target:**

| Target | Safe after the drop? | Why |
|---|---|---|
| R4, 0.111.0 | Yes | Touches `chunks` nowhere while `copied?/0` is true (both ledgers done on prod). One side effect: R4 still lists `chunks` in `Repo.@tenant_tables`, so its `TenancyGuard` boot probe counts one table short and logs a `RLS role attributes and observed behaviour DISAGREE` warning plus `tenancy_divergence` telemetry each boot; `enforced?/0` stays true (`combine/2`), nothing is unlocked. Expected noise, not a fault. |
| 0.110.0, 0.109.x, 0.108.0, 0.107.1 | No | Every re-index, de-index, trash strip, CleanupVault and hard delete fails on the missing table. The floor gates refuse them. |

**Data restore only via the snapshot**, and only if a release below R4 had to
run again (which also needs a floor lowering, Todd's call): restore the
snapshot to a new instance from `engram-breakglass`, run the migration's
`down` on prod (empty table), copy `chunks` across with
`pg_dump -t chunks` / `pg_restore --data-only`, then drop the temp
instance. Nothing reads those rows on R4 or later, so we do not expect this.

- **RPO for `chunks`: zero in practice.** Nothing on prod has written
  `chunks` since the latch (2026-12-08 23:56Z) except 0.108.0 to 0.110.0's
  deletes on re-index, which only remove rows; R4 writes nothing. The
  snapshot holds every row the drop removes. No other table changes, so no
  whole-instance restore is ever needed for this step.
- **RTO, estimated, not measured:** about 20 to 40 minutes to restore a
  20 GB snapshot to a new instance, 10 to 20 minutes to copy about 0.75 GB
  back, so 1 to 1.5 hours.

## 5. Flags

Prod `main/envs/prod/service_flags.json` today: `chunk_points_backfill:
true`, no `chunks_write_stop`, no `chunks_contract`. Staging has
`chunk_points_backfill: true`.

- **Before R5 (infra PR A, merge while R4 runs):** remove
  `chunk_points_backfill` from prod and staging JSON. R5 no longer knows the
  key and would log `service flag rejected key=chunk_points_backfill
  (unknown key)` as an error on every flags load; R4 reads its absence as
  the default (on) but the copy stays off by `copied?/0`. Add
  `chunks_contract` to `service_flags/schema.json`, so an emergency stop is
  a reviewed one-line flags PR. Do not set `chunks_contract` in prod JSON
  while R4 runs: R4 would reject it as unknown (an error line).
- **During:** absent means on. Emergency stop before the deploy:
  `"chunks_contract": false` (only once R5 is the running release, or
  accept R4's one error line per load).
- **After (infra PR B, after the 24 h watch):** remove
  `chunk_points_backfill` and `chunks_write_stop` from `schema.json`. Both
  are dead keys on every release at or above the floor.

## 6. Release sequencing and watch list

1. Merge release PR Engram#2903 (0.111.0, R4) after checking its changelog;
   merge the infra PR it opens; verify `/api/health` build_sha. Start the R4
   watch (precondition 1).
2. Infra PR A (flags, section 5).
3. After the 0.111.0 tag exists: push the R5 branch through the CI slot and
   open it as a draft PR (floor raise included; its CI floor check goes
   green only then). Run rollback-compat `chunks-drop`. Reviews per the
   Definition of Done (adversarial review, delta check from a fresh agent:
   this is a data path).
4. Merge R5; staging follows main and runs the drop. Record elapsed time and
   lock lines (precondition 7). Check staging search works.
5. Pre-flight on prod: V1 to V7. Snapshot (section 4). Todd's yes.
6. In the 23:00 to 04:00 UTC window: merge R5's release PR, then its infra
   PR. Watch the rollout to completion (`/api/health`), then run A1 to A6.
7. Watch 24 h, then infra PR B. Delete the snapshot after 30 days on Todd's
   say.

**Watch list (Loki, Grafana, RDS):**

- Boot: `chunks_contract done elapsed_ms=` (once, first R5 task);
  `chunks_contract deferred` or `lock timeout attempt=` (retry, then next
  boot); `chunks_contract floor=` (floor not raised: stop);
  `chunks_contract copy_` lines (must not appear on SaaS).
- Errors: `relation "chunks" does not exist` (a surviving reader: page
  someone), `service flag rejected key` (flags PR A missed).
- `RLS role attributes and observed behaviour DISAGREE`: only expected after
  a rollback to R4.
- Search and index error rates, embed queue depth, `/api/health`.
- Postgres during the window: lock waits on `notes`, `vaults`, `users`
  (pg_stat_activity `wait_event_type = 'Lock'`), p95 request latency (the
  slowest 5% of requests).
- RDS `FreeStorageSpace`: up by about 0.75 GB at the drop.

**Verification queries (read-only, maintenance role where RLS applies):**

- V1 ledgers: `SELECT name, version, completed_at FROM data_migrations WHERE name IN ('chunk_points_backfill','chunks_write_stopped','chunks_contract');`
- V2 writes (twice, 48 h apart, both equal): `SELECT n_tup_ins, n_tup_upd, n_tup_del, n_live_tup, now() FROM pg_stat_user_tables WHERE relname = 'chunks';`
- V3 coverage (must be 0; off-peak): `SELECT count(*) FROM chunks c JOIN notes n ON n.id = c.note_id AND n.kind = 'note' AND n.deleted_at IS NULL WHERE NOT EXISTS (SELECT 1 FROM chunk_points p WHERE p.point_id = c.qdrant_point_id) AND NOT EXISTS (SELECT 1 FROM chunk_points p WHERE p.note_id = c.note_id AND p.position = c.position);`
- V4 size: `SELECT pg_size_pretty(pg_total_relation_size('chunks')), pg_size_pretty(pg_relation_size('chunks')), pg_size_pretty(pg_indexes_size('chunks'));`
- V5 dependents: `SELECT conname FROM pg_constraint WHERE confrelid = 'public.chunks'::regclass;` (0 rows); `SELECT classid::regclass, objid::regclass::text, deptype FROM pg_depend WHERE refobjid = 'public.chunks'::regclass AND classid = 'pg_class'::regclass;` (only its indexes); `SELECT proname FROM pg_proc WHERE prosrc ~ '\mchunks\M' AND pronamespace = 'public'::regnamespace;` (only `chunks_sync_note_counts`); `SELECT viewname FROM pg_views WHERE definition ~ '\mchunks\M';` (0 rows).
- V6 baseline: `SELECT count(*) FROM chunk_points;` and `SELECT sum(points) FROM note_index_state;`
- V7 sessions: `SELECT pid, now() - xact_start AS age, state, left(query, 60) FROM pg_stat_activity WHERE xact_start < now() - interval '1 minute';` and `SELECT l.pid, l.mode, l.granted FROM pg_locks l JOIN pg_class c ON c.oid = l.relation WHERE c.relname = 'chunks';` (both empty)
- A1 gone: `SELECT to_regclass('public.chunks'), to_regproc('public.chunks_sync_note_counts');` (both NULL)
- A2 no dependents: `SELECT count(*) FROM pg_class WHERE relname IN ('chunks_pkey','chunks_note_id_position_index','chunks_vault_id_index','idx_chunks_user','chunks_qdrant_point_id_index');` plus `pg_policy` `tenant_isolation_chunks`, `pg_trigger` `chunks_sync_note_counts_%`, `pg_statistic_ext` `chunks_user_vault_stats` (all 0)
- A3 `chunk_points` unchanged by the step: V6 again; any difference must match live indexing in the same minutes (the SaaS step writes no `chunk_points` row: no `chunks_contract copy` line in Loki).
- A4 ledger: V1 shows `chunks_contract` done.
- A5 search: an MCP `search_notes` for a known phrase on Todd's vault returns its note; search error rate flat.
- A6 storage: `FreeStorageSpace` step up in CloudWatch.

## 7. Storage reclaimed, and what is not

- Reclaimed at commit: the whole `chunks` relation, heap and indexes,
  about 0.75 GB (752 MB on 11-29; V4 gives today's figure). `DROP TABLE`
  unlinks the files, so no VACUUM or repack is needed for it. The space
  returns to the RDS instance's free space; **allocated storage (20 GB) does
  not shrink**, so the bill does not change unless storage is later resized
  down (RDS cannot shrink in place: that is a new instance).
- Not reclaimed until a repack: dead tuples the retirement left elsewhere:
  `note_index_state` rows rewritten by the `chunks` counter triggers and
  recounts, and `chunk_points` churn from R4's re-keys and clears. Those
  wait for autovacuum (space reused, not returned) or a `pg_repack`
  (`docs/context/` repack runbook, as `notes_repack` did).
- Added cost: the manual snapshot, up to about $2 a month while kept.

## What needs Todd (one decision each, default in brackets)

1. Ship 0.111.0 (R4) to prod, with the self-host release note [yes].
2. Raise the rollback floor to release-v0.111.0: this removes 0.107.1 to
   0.110.0 as rollback targets for good [yes, once R4 has passed its 48 h
   watch].
3. Approve the R5 drop on prod customer data, in the 23:00 to 04:00 UTC
   window [yes, after preconditions 1 to 9].
4. Take or delegate the snapshot dispatch, and confirm it before the infra
   PR merges [Todd dispatches; agent verifies the run].
5. Keep the snapshot 30 days (about $2 a month) [yes].
6. Self-host strategy: copy inside the drop step (draft) versus keep the
   copy job one more release [copy inside the step].

## Open questions

- Object identities in the DDL log and the FK drop lock level on PG 18:
  confirmed only by the first rollback-compat and staging runs.
- Copy throughput per boot on a real self-host: not measured.
- Whether a Grafana alert fires on `tenancy_divergence` telemetry after a
  rollback to R4: not checked.
- Release numbering: if release-please cuts R4 as something other than
  0.111.0, `ChunksContract.reads_release/0`, `priv/release_floor` and this
  plan change together.
