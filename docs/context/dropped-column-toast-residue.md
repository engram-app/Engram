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
6. Disk check (below). Abort unless free >= max(3 GiB, 1.5 x estimate).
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

### Expected cost at prod size (deduced, not measured)

Prod 2026-11-29: heap ~420 MB, indexes ~1.09 GB, live varlena ~300 MB, so the
estimate is about 1.8 GB and the check needs max(3 GiB, 2.7 GB) = 3 GiB
against ~5.7 GB free.

- Duration: the copy reads ~420 MB heap and ~300 MB live TOAST and writes the
  same; then each index is rebuilt one after another (`-j` is not used, the
  instance is a burstable 2-vCPU `db.t4g.medium`). Expect 10-30 minutes.
  The run logs `elapsed_s` every minute and at the end; record the real
  number here after the run.
- WAL: every page of the new heap, TOAST and indexes is WAL-logged, so about
  1.5-2 GB of WAL. With `wal_keep_size = 2048 MB` and no replicas it is
  recycled after archiving; the transient peak sits on top of the flat
  ~2.2 GB floor.
- Disk peak: the new copy (~1.4-1.8 GB) plus transient WAL, so free storage
  may dip by up to ~3.5 GB before the old copy is dropped. The watchdog aborts
  under 1.5 GiB free. RDS storage autoscaling (free under 10% for 5 minutes)
  is the backstop: it would grow the allocation, which cannot shrink back.
- After: TOAST should drop from ~2.6 GB to under ~0.3 GB; free storage should
  rise by about 2.4 GB net.

Constant-time rule: one table, once. The ledger and the flag stop any repeat.

## Runbook

Before: no release in flight or planned for the next hour (ask the merge-queue
owner for the slot), staging validation not running, FreeStorageSpace above
4 GB, and the image running in prod contains `Engram.Release.NotesRepack` and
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
uncleanly (task killed, OOM) leaves the trigger and NO FORCE in place; the
next task of either kind (flip the flag again) recovers first. Nobody runs SQL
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

- The real client run is the `:pg_repack`-tagged test in
  `test/engram/release/notes_repack_test.exs`; it runs only with
  `PG_REPACK_TESTS=1` against a Postgres with the extension and the binary on
  PATH, which neither CI nor the dev box has.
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
- `docs/context/migrations-force-rls-data-dml.md` (the NO FORCE / FORCE pattern)
- engram-infra `docs/context/service-flags-as-code.md` (flags PR procedure)
- pg_repack 1.5.3 docs: https://reorg.github.io/pg_repack/
- AWS RDS pg_repack: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.PostgreSQL.CommonDBATasks.pg_repack.html
