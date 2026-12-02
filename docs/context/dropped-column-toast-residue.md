# Context Doc: A dropped Postgres column keeps its TOAST data until a table rewrite

_Last verified: 2026-12-01 (prod sizes: read-only measurement 2026-11-29; the
repack step: code and local tests, not yet run in prod)_

## Status

Open. The `notes` TOAST residue is still on disk in prod. The reclaim is built
(`Engram.Release.NotesRepack`, engram-infra `prod-notes-repack.yml`) and
approved; it runs when a flags PR sets `notes_repack: true` (runbook below).

## What This Is

`ALTER TABLE ... DROP COLUMN` only changes the catalog. It marks the column
`attisdropped` in `pg_attribute`, and it does not touch the heap or the TOAST
table. Every existing heap tuple keeps its TOAST pointers, so the out-of-line
values stay on disk. VACUUM does not reclaim them, because the tuples are still
live. The space comes back only when:

- a row is rewritten (an `UPDATE` writes NULL for dropped attributes in the new
  tuple version, and the old TOAST chunks become dead and vacuumable), or
- the whole table is rewritten (`pg_repack`, `VACUUM FULL`, or a rewriting
  `ALTER`).

Rows that are never updated keep their dead column's bytes for good.

## The prod case (notes, 2026-11-29)

- The `notes` TOAST table (`pg_toast_21258`) holds **2,567 MB** across 350,324
  live TOAST tuples.
- `notes` has 4 dropped columns (`attnum` 5, 11, 28, 56). These are the pre-R8
  body columns (`content_ciphertext`, `crdt_state_ciphertext`), dropped by
  R8(e). See `data-migrations-ledger.md`, section "Pruned (2026-11-07, R8(d))".
- Summing `pg_column_size` over every LIVE varlena column for all 245,134 rows
  gives about **300 MB**, with about 120 values over 2 KB. So nearly all of the
  2.5 GB is dead residue from the dropped columns.
- Effect: R8(e) freed no disk. Prod free storage fell from 6.3 to 5.3 GB over 7
  days, and the free-storage alert flaps at its 5 GiB threshold.

## How to check a table

Compare the TOAST relation size with what the live columns actually use, and
list the dropped columns:

```sql
-- TOAST size
SELECT c.reltoastrelid::regclass AS toast,
       pg_size_pretty(pg_total_relation_size(c.reltoastrelid)) AS toast_size
FROM pg_class c WHERE c.relname = 'notes';

-- dropped columns still in the catalog
SELECT attnum FROM pg_attribute
WHERE attrelid = 'notes'::regclass AND attisdropped;

-- live bytes (sum pg_column_size over each live varlena column)
SELECT sum(coalesce(pg_column_size(col_a), 0) + coalesce(pg_column_size(col_b), 0))
FROM notes;
```

A TOAST size far above the live sum, plus `attisdropped` rows, means residue.

Prod rules for the live-bytes sum (see the audit feedback in the workspace
memory): run it **one tenant per transaction**, under RLS, as
`engram_maintenance`, with `SET LOCAL statement_timeout = '5s'` and
`idle_in_transaction_session_timeout = '10s'`. Return counts and sums only,
never content. The catalog queries are cheap and can run once.

## Reclaiming the space

| Option | Lock | Verdict |
|---|---|---|
| `pg_repack` | brief ACCESS EXCLUSIVE at start and at swap | Chosen and approved. 1.5.3 is available on RDS; the run installs it and drops it again. |
| `VACUUM FULL notes` | ACCESS EXCLUSIVE for the whole rewrite | Not acceptable: blocks every read and write on `notes` for the duration. |
| Wait for UPDATEs | none | Does not finish. Cold notes are never rewritten. |

Plan: one `pg_repack` of `notes` **after release O+P**, so the same rewrite also
reclaims the dropped `path_*` columns. Do not repack twice.

## The repack step (`Engram.Release.NotesRepack`)

### Where it runs, and why

A one-off ECS task, not a boot step and not an Oban job:

- `pg_repack` must run as the table owner (pg_repack docs: "Only superusers or
  owners of tables and indexes can use the utility"). The owner is the RDS
  master login, and only `entrypoint.sh`'s evals hold it: the entrypoint
  `unset`s `MIGRATOR_DATABASE_URL` before the BEAM starts, on purpose. An Oban
  job on the worker would need that login inside the running app.
- It runs for minutes, far past the boot steps' 15 s shared budget
  (`Engram.Release.BootStep`).

So `entrypoint.sh notes-repack` runs `Engram.Release.NotesRepack.main/0` as an
eval on the migrator login, and skips everything else (no migrations, no app).
engram-infra's `.github/workflows/prod-notes-repack.yml` starts that task
(`aws ecs run-task`, the web service's task definition and network, like
`prod-schema-verify`) after CI applies a main push that **changed**
`notes_repack` in `main/envs/prod/service_flags.json`. There is no
`workflow_dispatch`: every run is a reviewed flags PR. Self-host never runs it.

The client binary is in the release image: `pg_repack` 1.5.3 from the PGDG
package `postgresql-18-repack_1.5.3-3.pgdg12+1`, pinned by sha256 per arch in
the `Dockerfile` (only the binary is unpacked; at runtime it needs libc and
`libpq5`). The build asserts `pg_repack --version` is `pg_repack 1.5.3`, and
the run asserts it equals `pg_available_extensions.default_version` before
installing anything: pg_repack refuses a client/extension mismatch (pg_repack
docs, Diagnostics; AWS: "The extension version must be the same for both the
client and the server").

### What a run does

1. Session advisory lock: one run at a time (a second exits `busy`).
2. Recovery, whatever the flag says: terminate sessions with
   `application_name = 'pg_repack'`, `DROP EXTENSION IF EXISTS pg_repack
   CASCADE` (the documented cleanup of an interrupted run's trigger and log
   table, pg_repack docs Diagnostics and AWS), `FORCE ROW LEVEL SECURITY` back
   on `notes`. It runs again at the end of every run.
3. Ledger `notes_repack` v1 done: stop (`skipped`).
4. Flag `notes_repack` (flags-only, default off) not `true`: stop
   (`disabled`).
5. `ALTER TABLE notes NO FORCE ROW LEVEL SECURITY`. The owner is subject to
   FORCE RLS and is not BYPASSRLS, so pg_repack's copy would read zero rows.
   NO FORCE only changes what the OWNER sees; `engram_app` and
   `engram_maintenance` keep their policies. Both the run's session and the
   client run with `row_security = off`, so if any policy still applied, the
   copy would raise instead of silently copying a filtered table.
6. Disk check (below). Abort unless free >= `NotesRepack.need_bytes/1` =
   max(`NotesRepack.min_free_bytes/0` (4.5 GiB), 1.2 x the worst-case peak
   `peak_bytes/1`: the copy plus all of its WAL retained).
7. Client version check, `CREATE EXTENSION pg_repack` (the master user is
   `rds_superuser`, which AWS documents as enough), record `notes`'
   relfilenode.
8. `pg_repack --no-superuser-check --no-order --table=public.notes
   --wait-timeout=60 --no-kill-backend` (AWS: "You must connect using the -k
   option"). The login goes through libpq env vars, never argv.
9. Every minute: a progress line, the flag (`false` or removed aborts), free
   storage (under 1.5 GiB aborts), a 3 h ceiling. Abort = SIGINT; pg_repack's
   handler cleans up its own objects, then recovery runs anyway.
10. Done only if the client exited 0 AND `notes` has a new relfilenode (a
    `--no-kill-backend` timeout can exit without rewriting). Then the ledger
    closes and the run logs TOAST bytes before and after.

### Locks and concurrent writes

From pg_repack 1.5.3 (docs "Details" and `bin/pg_repack.c`):

- ACCESS EXCLUSIVE twice, briefly: to install the trigger and log table, and
  for the final swap and drop. Each attempt runs under `SET LOCAL
  lock_timeout` of 100 ms, rising by 100 ms per retry to 1 s
  (`lock_exclusive`), so a queued attempt holds writers back at most 1 s.
  After `--wait-timeout` (60 s) with `--no-kill-backend` it gives up instead
  of cancelling app queries.
- The swap replays at most `switch_threshold` (default 100) logged rows under
  the lock (it applies the log in batches until a batch is that small), so the
  ACCESS EXCLUSIVE hold is milliseconds.
- In between: SHARE UPDATE EXCLUSIVE on `notes` (1.5.3 changelog). INSERT,
  UPDATE and DELETE run normally and are captured by an AFTER trigger into
  `repack.log_<oid>`. The trigger function is SECURITY DEFINER
  (`lib/pg_repack.sql.in`), so `engram_app` needs no grant on the log table;
  we do NOT run AWS's optional `GRANT INSERT ... TO PUBLIC`, which would let
  any role inject rows into the replay.
- DDL on `notes` waits for the whole run: a release whose migrations or boot
  steps ALTER `notes` would hit its 5 s lock timeout. Do not release during a
  run.
- The copy runs in one long transaction, so the long-transaction alert may
  fire and VACUUM's horizon is held for the copy's length.
- Dropped columns are copied as `NULL::integer` (`get_columns_for_create_as`),
  which is the point: their TOAST is never read.

### Disk source: CloudWatch, not arithmetic

Postgres cannot see RDS free disk. Options compared:

| Source | Verdict |
|---|---|
| CloudWatch `FreeStorageSpace` (`GetMetricStatistics`, MINIMUM of the last 15 min, 1-min periods) | **Chosen.** The number the 5 GiB alert uses; counts WAL, temp files, logs and filesystem overhead. Needs one IAM grant (engram-infra `rds.tf` `app_read_rds_free_storage`, on the app IAM user because ex_aws signs with its static keys). No datapoint is an abort. |
| Allocated storage from TF env minus `pg_database_size` minus WAL | Rejected. Storage autoscaling (`max_allocated_storage = 100`) changes the allocation outside TF, and `pg_database_size` misses WAL, temp files, other databases and filesystem overhead, so it overstates free space: the unsafe direction. |

Estimate = `pg_relation_size(notes)` + `pg_indexes_size(notes)` (today's,
larger than the rebuilt ones) + the sum of `pg_column_size` over every live
varlena column (reads TOAST pointers, not values; inline values are counted
twice). All upper bounds.

### Expected cost at prod size (projected, not measured)

Method: `docs/context/backfill-wal-projection.md`. Its two lessons decide the
shape here: WAL per row depends on full-page images (FPI), and the prod disk
gate is the WAL RATE plus `FreeStorageSpace`, not the total.

Inputs (prod, 2026-11-29): 245,134 rows; heap ~420 MB; indexes ~1.09 GB;
live varlena ~300 MB (~120 values over 2 KB).

FPI per row, the term that doubled that doc's backfill: about **0** here.
Every page pg_repack writes is a page of a NEW relation. Heap and TOAST
inserts into a freshly extended page are logged with the init-page flag, not
a page image, and a btree build writes each finished page once
(`log_newpage`), which is the page image itself and nothing more. Density
matching does not apply: there is no old page touched twice across a
checkpoint. So WAL is close to the bytes written:

| Part | WAL (deduced) |
|---|---|
| Heap copy: live tuple bytes + ~60 B record overhead x 245k rows | 0.3-0.43 GB |
| TOAST copy: ~300 MB of live out-of-line values, ~2 KB chunks, + their TOAST index inserts | 0.3-0.35 GB |
| Index builds: one page image per page of each rebuilt index (today 1.09 GB; rebuilt from a packed heap, smaller) | 0.7-1.09 GB |
| Log-table replay of app writes during the run, ANALYZE | under 0.05 GB |
| **Total** | **~1.4 GB modeled, ~2.0 GB pessimistic** (no index shrink, heap fully live, +15% records) |

Duration: no `-j` (burstable 2-vCPU `db.t4g.medium`), indexes rebuilt one by
one. The I/O is ~0.75 GB read (heap scan, ~150k TOAST chunk fetches by
index) and ~3.5 GB written (new relations + WAL) against gp3's 125 MB/s and
3,000 IOPS baseline: under a minute of pure throughput, a few minutes once
the TOAST fetches are random and each index build rescans the new heap. Plus
waiting for transactions older than the copy. **Expect 5-15 minutes**; the
3 h watchdog ceiling is a backstop, not an estimate.

Rate, the gate the projection doc names: ~1.4-2.0 GB over 5-15 min is
**6-24 GB/h**, against prod's normal 0.8-1.2 GB/h. `TransactionLogsDiskUsage`
held flat at 2.35-2.55 GB at the normal rate because WAL is archived and
recycled; at 10-20x that rate archiving can fall behind, so count the whole
run's WAL against free disk in the worst case.

Disk peak, worst case: new copy (~1.4-1.8 GB, until the old one is dropped at
the swap) + all of the run's WAL retained (~2.0 GB) = **~3.8 GB**, against
~5.7 GB free: ~1.9 GB left. The pre-check enforces this in code, from the
sizes measured at run time: free must be at least max(4.5 GiB, 1.2 x (copy +
copy x 1.15)) (`NotesRepack.need_bytes/1`; the floor is
`NotesRepack.min_free_bytes/0`, the one value the runbook cites). At prod's
~1.8 GB estimate the peak term is ~4.6 GB, so the 4.5 GiB (~4.8 GB) floor
binds. The watchdog's 1.5 GiB abort line stays as the in-run guard. RDS storage autoscaling
(free under 10% for 5 minutes) is the last backstop; it grows the
allocation, which cannot shrink.

After: TOAST from ~2.6 GB to under ~0.3 GB; free storage up about 2.4 GB net
once WAL settles back to its floor. Record the real numbers here after the
run (the run logs `elapsed_s`, TOAST before/after; the CloudWatch metrics
are `TransactionLogsGeneration`, `TransactionLogsDiskUsage`,
`FreeStorageSpace`).

Constant-time rule: one table, once. The ledger and the flag stop any repeat.

### The boot safety net

`Engram.Release.migrate/0` (every task start, web and worker) calls
`NotesRepack.ensure_forced/1` after the boot steps. It tries the run's
session advisory lock (`NotesRepack.lock_key/0`, which a run holds from its
first statement to its final recovery). If it wins and `notes` has FORCE
off, it logs `notes_repack boot check found notes FORCE ROW LEVEL SECURITY
off with no run; restoring` at error and re-forces it (5 s lock timeout). If
a run holds the lock it does nothing: re-forcing mid-run would make the
run's copy (as the owner) read zero rows. It never fails boot.

### Proof before prod: the `pg-repack` CI job

`verify.yml` job `pg-repack` (dispatch `-f pg_repack=true`, or `[pg-repack]`
in the HEAD commit message) runs the `:pg_repack` test end to end. Seed: two
tenants, 1,000 committed notes each, every row carrying ~4 KB of random
out-of-line bytes in a column that is then dropped (prod's residue shape).
During the whole run a writer cycles across both tenants: inserts (the
fixture's real insert path), 4 KB random `title_ciphertext` rewrites on 20 hot
notes per tenant (TOASTed updates), and deletes. Each write commits in the
same transaction as its row's md5 in `repack_truth`, a plain table pg_repack
never touches. Asserts:

- writes of every kind, for both tenants, committed between the run's start
  and end (the trigger and log replay were exercised);
- no write took 5 s or more (the lock steps and the swap), and none failed;
- after the swap, `notes`' row count and md5 over (id, md5 of the row) equal
  `repack_truth`'s: every committed write is present, nothing else is;
- a new relfilenode, RLS enabled, FORCE on and the policy list unchanged,
  TOAST under a quarter of before, the ledger done, the extension gone, and a
  second run `skipped`.

Image choices (`ci/pg-repack/`): the server is `postgres:18.4-bookworm`, the
same 18.4 every CI job runs, in its bookworm variant because the one pin
(`scripts/pg-repack-fetch.sh`, PGDG's bookworm build of 1.5.3, by sha256) is
the file the release image takes its client from. The extension files are
unpacked from that `.deb`, not apt-installed, so the server stays 18.4 (the
package's Depends would pull a newer 18.x). PostgreSQL keeps the extension
ABI stable within a major. The client runs where mix runs
(`engram-mix-builder:ci` + `libpq5` + the pinned binary, selected with
`MIXW_IMAGE`). The job ran nowhere yet when this was written: its first green
run is the precondition below.

## Runbook

Before: a green `pg-repack` CI job on the commit being shipped; no release in
flight or planned for the next hour (ask the merge-queue owner for the slot);
staging validation not running; FreeStorageSpace above
`NotesRepack.min_free_bytes/0` (4.5 GiB; the run refuses to start below it,
or below 1.2 x its measured worst-case peak if that is higher); and the image running in prod contains `Engram.Release.NotesRepack` and
the `pg_repack` binary (a release after this lands). The engram-infra PR that
adds the flag key, the workflow and the IAM grant must be merged and applied
first.

### Trigger

One engram-infra PR: add `"notes_repack": true` to
`main/envs/prod/service_flags.json`. Run `bin/check-service-flags`, comment
`/tf-plan` (the plan shows only a new AppConfig hosted version and
deployment), get review, merge. The CI apply deploys the flag; then
`Prod notes pg_repack (one-off)` starts the task and waits for it (its job log
prints the task ARN, exit code and the `notes_repack` lines).

### Watch

- Loki: `|= "notes_repack"` (category `boot`, so info lines ship). Expect in
  order: `flags read source=appconfig value=true`, `started estimate_bytes=...
  free_bytes=... toast_bytes=...`, `pg_repack: INFO: repacking table
  "public.notes"`, a `progress elapsed_s=... free=... new_table_bytes=...
  log_rows=...` line every minute, then `done toast_bytes_before=...
  toast_bytes_after=... elapsed_s=...`. Any `notes_repack aborted reason=...`
  is an error line.
- CloudWatch `FreeStorageSpace` (the RDS panel or the free-storage alert): a
  dip of up to ~3.5 GB during the run, then a rise above the start.
- The long-transaction alert may fire during the copy; it is this run if the
  Loki progress lines are moving.

### Abort

An engram-infra PR setting `"notes_repack": false` (or removing the key).
Within about a minute of the apply, the run's watchdog SIGINTs the client and
logs `aborted reason=flag_off`, then runs recovery on its way out. The same
push also queues a recovery-only task: the workflow's concurrency group holds
it until the running job ends, so it starts after the run and finds nothing
to do (or exits `busy` if the run still holds its lock). A run that dies
uncleanly (task killed, OOM) leaves the trigger and NO FORCE in place. The
next app task start puts FORCE back (the boot safety net, an error line in
Loki), and the next repack task of either kind (flip the flag again) also
drops the leftover trigger and log table. Nobody runs SQL
or `aws ecs stop-task` by hand.

### Rollback

There is nothing to roll back after `done`: the table is the same rows in new
files, swapped in one transaction. Before `done`, any abort leaves the
original table untouched (pg_repack works out of place). Check after any
abort: Loki shows `notes FORCE ROW LEVEL SECURITY restored` or no NO FORCE
line, and no `repack` schema remains (the next run's recovery logs either).

### After

- A flags PR removing `notes_repack` (it starts a recovery-only task, which
  finds nothing to do).
- An engram-infra PR removing `app_read_rds_free_storage` from `rds.tf`.
- Record here: the run's `elapsed_s`, TOAST before/after and the
  FreeStorageSpace change.

### Not tested

- The `pg-repack` CI job had not run yet when this was written (see above).
- The CloudWatch call and the workflow's OIDC role on a `workflow_run` event
  were not exercised before the first prod run.

## WAL floor (related, not the cause)

`wal_keep_size = 2048 MB` is the RDS postgres18 engine default
(`Source=system`). It is not set in engram-infra Terraform. With no replicas it
shows as a flat ~2.3 GB `TransactionLogsDiskUsage` floor. Count it in the
free-storage budget when sizing a rewrite.

## Lesson

When a contract migration drops a large column, plan and size the table
rewrite in the **same release plan**. A `DROP COLUMN` alone frees no disk, and
a storage alert follows weeks later. The release table for a contract step
should name: the expected reclaim, the rewrite tool, its disk peak, and when it
runs (batched with any other pending drops on the same table).

## Related

- `docs/context/data-migrations-ledger.md` (R8 pruning history)
- `docs/context/migrate-data-rollback-trap.md` (staged column retirement)
- `docs/context/migration-column-type-rewrites.md` (which ALTERs rewrite, measuring via `relfilenode`)
- `docs/context/migrations-playbook.md`
- `docs/context/backfill-wal-projection.md` (the WAL method used above)
- `docs/context/migrations-force-rls-data-dml.md` (the NO FORCE / FORCE pattern)
- engram-infra `docs/context/service-flags-as-code.md` (flags PR procedure)
- pg_repack 1.5.3 docs: https://reorg.github.io/pg_repack/
- AWS RDS pg_repack: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.PostgreSQL.CommonDBATasks.pg_repack.html
