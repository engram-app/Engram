# analytics_events: monthly partitions with DROP retention (design)

_2026-12-16. Status: DRAFT design, docs only, no code. Resolves item 2 of
Engram#3005. Todd approved going ahead with the plan on 2026-12-16; every
prod step below still needs its own yes. The ordered release train is in
`docs/superpowers/plans/2026-12-16-analytics-events-partitioning.md`._

## 0. What this is, in one paragraph

`analytics_events` (525 MB, about 21.6k rows a day) is pruned by
`Engram.Workers.AnalyticsEventsPrune`, which deletes rows in batches. The
hourly run splits a shared cap of 20 batches of 5,000 rows across the three
raw events, so each raw event can lose at most about 720k rows a day. The
12-03 scale audit (workspace `docs/context/prod-db-scale-audit-1m-2026-12-03.md`,
F1) puts `mcp_tool_called` alone at about 3.8M rows a day at 1M users, so
the 90-day bound would never hold, and deleting about 14M rows a day would
be a vacuum and WAL storm anyway. This design splits the table into one
partition per month (and, inside each month, one partition for the raw
events and one for everything else), so retention becomes "drop the whole
partition": one catalog change, no row deletes, no cap. The live table is
not copied: it becomes the first ("legacy") partition, so the switch is a
few catalog statements under a short lock.

This is the Postgres stopgap. The 12-03 logs-and-events decision (D5 in
`docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`)
moves product events to PostHog in the long run. If D5 lands before 1M
users, most of this table goes away; this design keeps the table healthy
until then and does nothing that makes D5 harder.

### Inputs

- Engram#3005 (item 2; item 1, the `surface_active` read clamp, is shipped:
  `Insights.raw_since/1` returns `activity_since`).
- `lib/engram/workers/analytics_events_prune.ex` (#2995, #3016),
  `lib/engram/maintenance/prune.ex`, `lib/engram/insights.ex`,
  `lib/engram/insights/snapshot.ex`, `lib/engram/analytics/event_log.ex`,
  `lib/engram/analytics/folds.ex`, `lib/engram/accounts.ex`
  (`delete_analytics_history/1`).
- Migrations `20261020010000_create_customer_insights_tables_expand.exs`
  (table, FK to `users` with `ON DELETE CASCADE`, grants) and
  `20261021100200_brin_analytics_events_inserted_at.exs` (BRIN on
  `inserted_at`).
- `docs/context/migrations-playbook.md`, `docs/context/maintenance-db-role.md`,
  `docs/context/migrate-data-rollback-trap.md`, `lib/engram/release/boot_step.ex`
  (`BootStep.exclusive/5`), `docs/context/customer-insights.md`.
- Privacy policy (`engram-marketing/src/legal/privacy-2026-12-05.md`):
  "Analytics data: retained for up to 2 years, then deleted."

### Terms used below (defined once)

- **Partitioned table:** a parent table that holds no rows itself; each row
  is stored in exactly one child table (a **partition**) chosen by the
  **partition key** (here `inserted_at`, then `event`).
- **Leaf:** a partition that stores rows (it has no children).
- **Legacy partition:** today's `analytics_events` table, renamed to
  `analytics_events_legacy` and attached as the partition for every
  `inserted_at` before the cutover.
- **Cutover month start (B):** the first day of the first month that gets
  its own partition. Every row with `inserted_at < B` lives in legacy.
- **Raw events:** `mcp_tool_called`, `mcp_oauth_token_issued`,
  `surface_active` (`@raw_events`), kept 90 days. **Kept events:**
  everything else, including both `*_rollup` events, kept up to 2 years.
- **ACCESS EXCLUSIVE:** the Postgres lock that blocks every read and write
  of a table while held. **SHARE UPDATE EXCLUSIVE:** blocks other DDL and
  vacuum only; reads and writes continue.
- **SECURITY DEFINER function:** a SQL function that runs with its owner's
  rights, not the caller's.
- **Owner-run boot step:** `Engram.Release.BootStep`, a step that runs on
  the migrator (owner) connection after migrations on every boot until its
  ledger row says done, with a flags-only kill switch, a 15 s budget, a 5 s
  `lock_timeout` for ALTER statements, and "never fails boot".
- **48 h gate:** the previous release is live and clean for 48 hours before
  the next step.

## 1. Where we start (measured)

| What | Value | Source |
|---|---|---|
| Size | 525 MB (heap about half, indexes about half) | phase 2 spec section 1, 12-13 |
| Rows per day | about 21.6k (23k-38k in the 12-03 sample) | phase 2 spec D4, audit F1 |
| Bytes per row with indexes | about 381 | audit F1 |
| Mix | `mcp_tool_called` 27%, `surface_active_rollup` 20%, `mcp_oauth_token_issued` 15% (no longer written per refresh), `surface_active` 14%, `mcp_tool_called_rollup` 9% | audit F1 |
| Indexes | pkey `(id)`, `(user_id, inserted_at)`, `(event, inserted_at)`, BRIN `(inserted_at)` | migrations |
| Engine | PG 18.3 on db.t4g.medium | audit baseline |
| At 1M users (est) | about 14M rows a day, about 5.3 GB a day at 2-year retention | audit F1 |

Writers: one, `Analytics.EventLog`, a buffered `INSERT ... SELECT FROM
unnest(...)` every 5 s. `inserted_at` is set on our server at record time
(`DateTime.utc_now()`, or midnight UTC for the two day-precision events),
never by a client, so a row is never far from "now".

Readers: Insights (operator reports, via `Repo.maintenance()`), the daily
snapshot (`Insights.Snapshot`, one day at a time), account opt-out
(`delete_analytics_history/1`, by `user_id`), the user delete cascade (FK),
and the prune. Nothing reads or joins by `id`; the prune is the only user
of the primary key.

## 2. Partition key and layout

### Key: `inserted_at`

`analytics_events` has one timestamp, `inserted_at`. There is no separate
`captured_at` here (that column belongs to `user_daily_metrics`). Every
time-bounded reader already filters on `inserted_at`, so the planner can
skip whole months.

### Layout: month first, then raw versus kept

```
analytics_events                     PARTITION BY RANGE (inserted_at)
  analytics_events_legacy            FROM (MINVALUE) TO (B)        today's table
  analytics_events_y2027m02          FROM (2027-02-01) TO (2027-03-01)
                                     PARTITION BY LIST (event)
    analytics_events_y2027m02_raw    FOR VALUES IN ('mcp_tool_called', 'mcp_oauth_token_issued', 'surface_active')
    analytics_events_y2027m02_kept   DEFAULT
  analytics_events_y2027m03 ...
```

Why two levels. Retention differs by event: raw events 90 days, kept events
up to 2 years. A month that held both could not be dropped at 90 days
without losing two-year events, so the raw-event cut would stay a row
delete and the cap problem would stay. The second level puts each month's
raw events in their own leaf, which can be dropped at 90 days while the
kept leaf lives on.

Why month first (not raw/kept first). The legacy table mixes both kinds of
events, so it can only be attached under a time range at the top level. A
raw/kept top level would force a copy of the 525 MB table.

Why `DEFAULT` for kept. A new event name lands in the kept leaf with no
schema change and gets the safe (longer, policy-bounded) retention. Moving
an event between classes changes only months created after the change:
older months keep the class the event had when it was written. That is the
right answer for raw to kept; for kept to raw, older rows keep two-year
retention (as today), which is noted in the PR that moves it.

One source of truth for the raw list: `@raw_events` in
`AnalyticsEventsPrune`. The partition job passes it to the database
function (section 4), which writes it into each new month's raw bound.

### Granularity: monthly, and what that does to retention

| Class | Drop rule | Real age on disk | Why this side |
|---|---|---|---|
| Raw | drop month M's raw leaf when M's END is 90 or more days ago | 90 to about 121 days | Insights reads raw events 90 days back (`raw_since/1`); dropping early would undercount |
| Kept | drop month M when M's START is 723 (730 - 7) or more days ago | about 693 to 723 days | the privacy policy says "up to 2 years", so never older than 730 days, with a week of slack for missed daily runs |
| Legacy | row deletes, as today, until every row is older than 730 days, then drop | exact, as today | it holds both classes |

Raw rows live up to about 31 days longer than today's exact 90. That is an
internal limit, not a policy promise, and the Insights clamp keeps reading
exactly 90 days, so reports do not change. Kept rows go up to about 37 days
before 730; only a report run with the maximum 730-day window can notice,
so the plan adds `events_since` (start of the oldest kept month) to the
report like `activity_since` (P3). Weekly raw leaves would tighten the raw
side to 90-97 days at four times the partition count; rejected for now,
easy to change later because each month's layout is created on its own.

### The flag and the rollups

- `analytics_raw_retention` (flags-only, default on) keeps its meaning:
  when `false`, the job passes 730 days for raw leaves too. Leaves already
  dropped do not come back, which matches today's comment in
  `Insights.raw_since/1`.
- `surface_active_rollup` and `mcp_tool_called_rollup` are kept events:
  they land in the kept leaf and live up to 2 years, as #2995 intends. The
  rollups are not a summary of the raw events (only the counts no later raw
  event carried, `Analytics.Folds`), so tool volume older than 90 days still
  survives only in `user_daily_metrics` / `user_monthly_metrics`, written by
  the daily snapshot from raw plus rollup for yesterday. The snapshot reads
  one day, which is one month leaf (two at a month boundary). Unchanged.
- Insights item 1 (`activity_since`, `tools_since`) is unchanged and still
  correct: raw rows exist for at least 90 days.

## 3. Converting the live table without a long lock

### Options

| | A. Attach the live table as a legacy partition (chosen) | B. New partitioned table, dual-write, paced backfill, swap |
|---|---|---|
| Rows copied | 0 | all (525 MB today) |
| Extra WAL | kilobytes (catalog only) | about 1 GB or more (heap, three indexes, full-page images; est) |
| Extra disk during | none | a second copy until the swap |
| Releases | 3 now (+1 cleanup later) | 4-5 (expand, dual-write, backfill, read switch, write stop) |
| Writer change | none | `EventLog` writes twice, with its own failure modes |
| Longest lock | catalog statements under a 5 s `lock_timeout` | same at the swap, plus backfill load |
| Downside | legacy keeps the old row-delete prune until its newest row is 2 years old (it never grows after B; today's volume) | none lasting |

A wins on every axis that matters here. The table is small today and the
row prune handles today's volume, so leaving legacy on the row prune is
free. B only pays off if legacy were already too big to prune by rows,
which it is not.

Rejected as well: `pg_partman` (RDS has it, but a self-hoster's stock
Postgres image does not, and self-host must converge with no operator
step); two separate tables (every reader would need a `UNION ALL`).

### How the swap avoids a long lock

Four facts make every step a catalog change:

1. **No copy:** the old table is renamed and attached, not rewritten.
2. **No validation scan at attach:** attaching a table as a partition
   normally scans it to prove every row fits the bound, under ACCESS
   EXCLUSIVE on that table. A validated `CHECK (inserted_at < B)` on the
   table lets Postgres skip that scan. The CHECK is added `NOT VALID`
   (brief lock, no scan), then validated under SHARE UPDATE EXCLUSIVE (reads
   and writes continue while it scans the heap).
3. **Indexes are reused:** the parent's indexes are declared with the same
   definitions as legacy's existing ones, so attach adopts them instead of
   building new ones. Asserted by a test (section 7) because a mismatch
   silently turns into a build under lock.
4. **No foreign key on the partitioned parent.** A parent FK to `users`
   would be cloned onto every leaf. Creating or attaching a leaf with an FK
   locks `users` SHARE ROW EXCLUSIVE (blocks signups and every `users`
   write), and dropping a leaf with an FK removes its constraint, which
   takes ACCESS EXCLUSIVE on `users` (Postgres `RemoveConstraintById`),
   blocking every read of `users`, auth included, for as long as the drop
   waits (up to its 2 s `lock_timeout`, with every new `users` query queued
   behind it). That would hit `users` at every swap, every monthly create
   and every retention drop (deduced from the Postgres source; section 9
   has the staging `pg_locks` check). Legacy keeps its own FK as a
   partition-local constraint (allowed) until legacy is dropped; erasure
   for rows from B on is explicit (section 5).

B (the cutover month start) is the first day of the month after the swap
runs, or the month after that if fewer than 7 days remain. Until B every
new row still lands in legacy (its range is `MINVALUE` to B), so the swap
changes no data, and undoing it before B is catalog-only too.

### The swap step (owner-run boot step `AnalyticsPartitionSwap`)

A boot step, not a migration, because it needs a kill switch (prod waits
for Todd's yes), must never fail boot, and retries on the next boot. Flags
key `analytics_partition_swap`, default on (self-host has no flags source,
so it converges on its own); prod sets it `false` before the release ships.

0. **Cleanup, whatever the kill switch says** (the `NotesRepack` cleanup
   pattern). If `analytics_events` is not partitioned and still carries
   `analytics_events_before_cutover`, drop it. This runs even when
   `analytics_partition_swap` is `false`, so the step is registered with
   the cleanup outside the flag gate (or as a second, always-on step).
   Why: a CHECK left behind by an aborted swap rejects every insert from
   its B on (SQLSTATE 23514 on the whole 5 s `EventLog` batch, so every
   analytics row is lost from B until someone notices). The natural abort
   (the swap defers, the operator sets the flag back to `false`) would
   otherwise leave it forever.
1. If `analytics_events` is already partitioned (`pg_partitioned_table`),
   mark done.
2. Pick B. All date math and every bound literal in UTC (`SET LOCAL
   TimeZone = 'UTC'`, bounds written as `'2027-02-01 00:00:00+00'`):
   `inserted_at` is `timestamptz`, so a bare `'2027-02-01'` would be read
   in the session time zone.
3. `ALTER TABLE analytics_events ADD CONSTRAINT analytics_events_before_cutover
   CHECK (inserted_at < B) NOT VALID` via `BootStep.exclusive/5`.
   (`inserted_at` is `NOT NULL`, so this CHECK implies the range bound's
   `IS NOT NULL` part and the attach can skip its scan.)
4. `ALTER TABLE analytics_events VALIDATE CONSTRAINT ...` (SHARE UPDATE
   EXCLUSIVE; heap scan of about 260 MB).
5. One transaction through `BootStep.exclusive/5` (ACCESS EXCLUSIVE on the
   old table, `lock_timeout` 5 s, as many attempts as the budget leaves):
   - rename `analytics_events` to `analytics_events_legacy`, and its
     indexes, pkey and FK to `*_legacy` names;
   - `CREATE TABLE analytics_events (LIKE analytics_events_legacy INCLUDING
     DEFAULTS) PARTITION BY RANGE (inserted_at)`, no FK (fact 4 above),
     partitioned indexes `(user_id, inserted_at)`,
     `(event, inserted_at)`, BRIN `(inserted_at)` (same definitions as
     legacy's), no primary key (section 5);
   - create the months B, B+1, B+2 detached, each with its raw and kept
     leaves (empty tables: instant), and attach them;
   - `ALTER TABLE analytics_events ATTACH PARTITION analytics_events_legacy
     FOR VALUES FROM (MINVALUE) TO (B)`;
   - grants on the parent (section 5) and ownership to
     `engram_analytics_owner`.
6. Ledger done. Log `analytics_partition_swap done cutover=B legacy_rows=<reltuples>`.

On any failure or deferral after step 3 (VALIDATE timeout, lock timeouts,
budget spent, an error), the step drops the CHECK in the same session
before it returns; step 0 is the backstop if that drop also times out.
The next boot redoes steps 3 and 4.

**Boot budget.** `BootStep` has ONE 15 s budget for all steps of a boot
(`lib/engram/release/boot_step.ex`), and each statement's
`statement_timeout` is what is left of it. The VALIDATE scan and the swap
transaction share it, so "3 attempts of 5 s" cannot all fit after a
multi-second VALIDATE: the real number is whatever the remainder allows,
often one. The staging run (plan, P2) must show VALIDATE on a prod-size
copy taking at most 5 s cold, leaving two lock attempts. If it does not,
the fallback is NOT a one-off eval like `NotesRepack` (self-host never runs
those, and self-host must converge with no operator step): it is to move
steps 3 to 5 into an owner-run path with its own budget that also runs on
self-host, decided before P2 merges.

Old code keeps working through the swap: the name, columns and types are
the same. Postgres re-plans a cached statement against the new table after
DDL, and the INSERT returns no rows, so "cached plan must not change result
type" cannot fire. Staging proves it with the previous release inserting
across the swap (plan, P2 gate).

### Undo before B: `AnalyticsPartitionUnswap`

Pre-built rollback, per the standing rule: a second boot step in the same
release, flags key `analytics_partition_unswap`, default off, with its
flags PR open and green. Before B, it detaches legacy, drops the empty
parent and month leaves, renames legacy back and drops the CHECK, all in
one `BootStep.exclusive/5` transaction. After B it refuses (month leaves
hold rows) and logs why; from then on the rollback is code-only (section 6).

## 4. Partitions ahead of time, and DROP retention

### Who may run DDL

Today the only owner credential is the migrate eval at boot ("nothing
owner-run is scheduled after boot", `Engram.Release`). The app pool
(`engram_app`) and the maintenance pool (`engram_maintenance`) are DML-only.
A daily job needs to create and drop partitions, so:

- New role `engram_analytics_owner`, NOLOGIN, no attributes, created
  idempotently in `prepare_database/0` and by the P1 migration (same
  pattern as `engram_maintenance`). It owns the partitioned
  `analytics_events`, legacy and every partition. It gets `CREATE` on
  schema `public` (to create leaves); no `REFERENCES` (no FK on new
  leaves, section 3). `prepare_database` grants it to the migrator role
  `WITH INHERIT TRUE, SET TRUE` so future migrations can still alter the
  table. This grant is boot-critical, not a convenience: on PG 16+ a
  CREATEROLE user that creates a role gets only ADMIN on it (no INHERIT,
  no SET) unless `createrole_self_grant` says otherwise, and
  `prepare_database` runs `GRANT ... ON ALL TABLES IN SCHEMA public TO
  engram_maintenance` through `repo.query!` on every boot
  (`lib/engram/release.ex`, `@engram_maintenance_grants_sql`). Once the
  analytics tables belong to `engram_analytics_owner`, a migrator holding
  no privilege on them makes that GRANT fail outright, which raises and
  crash-loops every task. So the membership grant runs in
  `prepare_database` before the grant list, and a test runs
  `prepare_database` twice on a partitioned schema as a non-superuser
  migrator.
- Two SQL functions, both SECURITY DEFINER, owned by
  `engram_analytics_owner`, `EXECUTE` revoked from `PUBLIC` in the same
  transaction that creates them and granted to `engram_maintenance` only:
  - `analytics_events_create_partitions(ahead int, raw_events text[])`
    (P1): creates missing months, never drops;
  - `analytics_events_drop_partitions(raw_days int, kept_days int)` (P3,
    a new function, not a `CREATE OR REPLACE` of the first): drops only.
  Two functions, not one with a drop argument, so the kill switch is the
  caller not calling: a rollback to P2 code (which never calls the drop
  function) stops drops even though P3's migration stays applied, and
  `analytics_partition_drop: false` means the worker skips the call.
  Because their owner only owns analytics tables, a bug or misuse can
  touch nothing else. This is a security boundary; the review must read it
  as one.

  Hardening, all required:
  - `SET search_path = ''` and `SET TimeZone = 'UTC'` on both functions;
    every relation written `public.<name>` and every function and operator
    `pg_catalog.`-qualified. Not `pg_catalog, public`: without an explicit
    `pg_temp`, Postgres searches the caller's temp schema FIRST for
    relations, so the caller could shadow `analytics_events` with a temp
    table; and on installs where `public` is writable by everyone
    (`Engram.Release` `reset_baseline` re-grants `ALL ON SCHEMA public TO
    public`; clusters upgraded from before PG15), `engram_app` could
    create a `public.format(text, text, ...)` overload that beats the
    variadic built-in and runs as the owner role.
  - Partitions are found through `pg_inherits` / `pg_partition_tree` of
    `public.analytics_events` and their bounds read from
    `pg_get_expr(relpartbound)`, never by name pattern; `CREATE TABLE`
    without `IF NOT EXISTS`, so a pre-planted table of the same name makes
    the run fail loudly instead of attaching it.
  - Input limits: `ahead` 1..12, `raw_days` at least 90, `kept_days`
    365..730 (never past the policy's 2 years), `raw_days <= kept_days`,
    each event name matching
    `^[a-z][a-z0-9_]{0,62}$`; every identifier and literal goes through
    `format('%I' / '%L')`.

  The create function returns `(created int, months_ahead int)`, the drop
  function `(dropped int)`; both do nothing (zeros, `months_ahead = -1`)
  when `analytics_events` is not partitioned.

  Rejected alternative: the same function owned by the migrator (RDS
  master). Simpler, but a SECURITY DEFINER function under `rds_superuser`
  is far too much power behind one `EXECUTE` grant.

### Creating ahead

Oban worker `Engram.Workers.AnalyticsPartitions` (queue `maintenance`, on
`Repo.maintenance()`), daily cron plus one run at boot (unique per day),
shipped in P1 (a no-op until the swap) so that every rollback target from
P1 on keeps creating months. The swap creates B, B+1 and B+2: a release
without the worker would give three months of runway before every insert
fails with 23514. It calls the create function with `ahead = 3`, so the
next three months always exist.
For each missing month the function creates the month table and its two
leaves as standalone tables, then attaches the month to the parent. Attach
takes only SHARE UPDATE EXCLUSIVE on the parent, so inserts never wait;
`CREATE TABLE ... PARTITION OF` would take ACCESS EXCLUSIVE on the parent,
so it is not used.

### Monitor for a missing future partition

- The worker emits `engram.analytics.partitions.months_ahead` (0..3) and
  logs `analytics_partitions created=<n> dropped=<n> months_ahead=<n>`.
- Grafana alert: `months_ahead < 2` for 24 h, or no successful run in 48 h.
  Two months of warning before inserts could fail.
- If inserts ever do fail for lack of a partition, Postgres raises "no
  partition of relation found for row" (SQLSTATE 23514). `EventLog.insert/1`
  today logs only the exception struct name; P1 adds the SQLSTATE to the
  `analytics events not stored` warning, and the alert matches `23514`.

### Retention becomes DROP

With `analytics_partition_drop` on (flags-only; code default on from P3,
prod `false` until Todd's yes), the same worker run also calls the drop
function, which:

- drops each month's raw leaf whose month ended `raw_days` or more ago;
- drops each whole month whose start is `kept_days - 7` or more days ago
  (oldest row about 723 days), so a few days of missed runs (the alert
  fires at 48 h) still never keep a row past 730;
- drops legacy once B is `kept_days` or more ago (every row in it is
  older than 730 days by then). Legacy still has its FK, so this one drop
  (about 2029) takes ACCESS EXCLUSIVE on `users`: it runs under a 200 ms
  `lock_timeout`, retried daily;
- runs each `DROP TABLE` under `SET LOCAL lock_timeout = '2s'`. A dropped
  leaf's parent is locked ACCESS EXCLUSIVE for the catalog change only; a
  long operator report holding that month makes the drop time out, and the
  next day's run retries. `DETACH ... CONCURRENTLY` would avoid the parent
  lock, but it cannot run inside a function (no transaction block), and
  for a raw leaf it is also refused because its month parent has a DEFAULT
  partition (the kept leaf). Leaves carry no FK, so a drop locks no
  `users` table (section 3, fact 4).

The row prune (`AnalyticsEventsPrune`) stays, scoped to legacy only: P1
adds `inserted_at < B` (in P1, not P2, so P1 is a safe rollback target
after B + 90 days, section 6) (B read once per run from legacy's partition bound
in the catalog, the one source of truth) to both the 90-day and the
two-year sweeps when the table is partitioned. Legacy never grows after B,
so the per-event cap is enough: its raw rows are gone 90 days after B and
its two-year rows go one by one as they age. The daily-metrics part of the
worker is untouched.

The row-pace cap disappears for every month from B on: a month's raw leaf
goes in one statement whatever its row count (3.8M rows a day or 30).

## 5. Indexes, primary key, RLS, grants, erasure

- **Indexes per leaf** (inherited from the parent's partitioned indexes,
  created on each new leaf automatically): `(user_id, inserted_at)` for
  per-user reads, opt-out deletes and the FK cascade; `(event,
  inserted_at)` for per-event reads; BRIN `(inserted_at)` for the
  snapshot's one-day range inside a month. On the kept leaf
  `(event, inserted_at)` matters most; on the raw leaf it separates the
  three events.
- **No primary key on the parent.** A partitioned table's primary key must
  contain the partition keys, so it would be `(id, inserted_at, event)`,
  about 40 bytes a row, for an index nothing reads. `id` stays a column
  (`uuidv7()` default) so the Ecto schema and old code are unchanged.
  Legacy keeps its own `(id)` pkey (a partition may have extra indexes),
  which its row prune uses. Saves the id index on every new row: about
  30 of today's 381 bytes a row (est).
- **RLS:** `analytics_events` has none (not a tenant table; it is in
  `rls_coverage_test`'s allowlist). Partitions have none either. The test's
  inventory reads `relkind = 'r'`, so after the swap it would list every
  leaf as an unexplained no-RLS table and stop seeing the parent (relkind
  `p`). P1 changes the inventory to include `p` and skip `relispartition`
  rows, so a partition is judged by its parent. Reads through the parent
  apply the parent's policies, so this matches what Postgres enforces.
- **Grants:** the parent gets the same grants the table has today
  (`engram_app` and `engram_maintenance` SELECT, INSERT, UPDATE, DELETE;
  any operator or audit role grant copied from legacy's ACL in the swap
  step). Privileges are checked on the table named in the query, so access
  through the parent needs no grants on leaves, and nothing in `lib/`
  names a leaf (a test greps for it). Leaves do pick up grants anyway:
  `prepare_database` re-runs `GRANT ... ON ALL TABLES IN SCHEMA public TO
  engram_maintenance` on every boot. Harmless (the same rights the parent
  already gives), but no test may assert "leaves have no grants".
- **Maintenance role:** reads (Insights) and the daily job connect as
  `engram_maintenance`. It needs `EXECUTE` on the function and the parent
  grants above, nothing on leaves.
- **Erasure and user delete:** `delete_analytics_history/1` deletes by
  `user_id` through the parent (one index probe per leaf, about 30 leaves
  at steady state). The parent has no FK (section 3, fact 4), so the user
  delete in `Accounts.Lifecycle` (the `users` row delete) must delete the
  user's `analytics_events` rows explicitly in the same transaction,
  through the parent, plus one Oban follow-up a minute later for a row the
  5 s `EventLog` buffer wrote after the delete. Legacy's own FK still
  cascades for legacy rows. This change ships in P1, before the swap, so
  no release with a partitioned table lacks it.
- **Unbounded readers** (`Insights.timeline/2`, the `paid` EXISTS, the
  snapshot's `keys_created`) touch every leaf through their index: about 30
  probes instead of 1. Fine at this leaf count; they would need a time bound
  only if leaf counts grew by an order of magnitude.

## 6. Expand / contract steps

No release switches reads and stops writes: reads and writes keep the one
name `analytics_events` throughout; the shape under it changes in P2, the
row prune is narrowed to legacy in P1 and the DROP retention starts in P3.

| Step | Release | What | Gate before the next step | Rollback | Todd yes + snapshot |
|---|---|---|---|---|---|
| 1 | P1 | Migration: role `engram_analytics_owner`, the create function (no-op while unpartitioned), grants. Code: `AnalyticsPartitions` worker (create only, no-op while unpartitioned); explicit analytics delete in the user delete (section 5); prune's outer DELETE adds `inserted_at < cutoff` and, when partitioned, `inserted_at < B` (legacy only; harmless today); `EventLog` logs the SQLSTATE; `rls_coverage_test` inventory fix | 48 h clean | redeploy previous; `down` drops the function (role stays, owned by `prepare_database`). Rollback to a pre-P1 release after the swap leaves no create-ahead (three months of runway): the floor is raised to P1 with the swap | release only |
| 2 | P2 | Code: `AnalyticsPartitionSwap` and `AnalyticsPartitionUnswap` boot steps, alert. Prod flags: `analytics_partition_swap: false` merged first | P2 live 48 h with the swap off | redeploy P1 | release only |
| 3 | P2 (flag) | Prod swap: flip `analytics_partition_swap` to true, force a new deployment in the 23:00-04:00 UTC window | 48 h clean, then B passes and new rows land in month B (count by leaf), then 48 h | before B: flip `analytics_partition_unswap` (pre-built flags PR) and redeploy. After B: code-only rollback to P1 or later; the shape stays | **yes + manual RDS snapshot** |
| 4 | P3 | Migration: the drop function (new, not a replace). Code: the worker calls it when `analytics_partition_drop` (default on) is true, `events_since` in reports. Prod flags: `analytics_partition_drop: false` until step 5 | P3 live 48 h | redeploy P2 (drops stop) | release only |
| 5 | P3 (flag) | Prod: flip `analytics_partition_drop` to true in the week the first raw leaf qualifies (B = 2027-02-01 gives about 2027-05-30) and before it, so the 90-day bound holds | first drop logged with the expected leaf; 48 h | flag off stops further drops; dropped leaves come back only from the snapshot or PITR (7 days) | **yes + manual RDS snapshot** |
| 6 | P4 | Cleanup once legacy is dropped (B + 730 days, about 2029-02) or when D5 replaces the table: delete the legacy row-prune code and the swap/unswap steps | none | redeploy P3 | release only |

Rollback floor (today `priv/release_floor` = `release-v0.111.0`). A release
older than P1 runs an unscoped row prune: the raw sweep's outer
`id = ANY(ARRAY(...))` and the two-year sweep's `id IN (subquery)` carry no
time predicate, so every batch reads every month leaf, and month leaves
have no `id` index. Today a month leaf holds about 650k rows, so up to 20
batches an hour each scan about 650k rows (slow, correct). At 1M users a
raw month leaf holds about 234M rows (7.8M a day x 30), so each batch scans
hundreds of millions of rows, 20 times an hour; pre-P1 releases also lack
create-ahead (three months of runway). So the floor must be at P1 or later
before the swap flag flips: S3 is gated on the floor raise being merged,
not merely asked with it.

P1 must then be safe in every state, including after B + 90 days. Adding
only `inserted_at < cutoff` to the outer DELETE is not enough: from
B + 90 days on, rows older than 90 days sit in month raw leaves for up to
31 days before their leaf is dropped, so a P1 prune without legacy scoping
would scan that overhang (up to a whole raw leaf, about 234M rows at 1M
users) on every batch, and row-delete rows the DROP path owns. So the
legacy scoping (`inserted_at < B`, B read from legacy's bound in the
catalog, no extra predicate while unpartitioned) ships in P1, not P2. With
it, P1's prune only ever touches legacy, which keeps its `(id)` pkey, and
P1 is a safe rollback target in every state.

Self-host (latest release only, decision 15 of the phase 2 plan): a
self-hoster on P2 or later gets steps 1-3 on the first boot with no flags
source (swap default on); P3 and later also turn drops on by default.
Their tables are small, so the swap is instant. If the self-host install
leaves `MAINTENANCE_DATABASE_URL` unset and the maintenance pool falls back
to the owner connection, `EXECUTE` is implied by ownership; a test covers
both pool setups.

## 7. Tests (each fails on main, passes with the change)

1. **The cap test (the point of #3005 item 2):** an expired month holds
   35,001 `mcp_tool_called` rows (more than the 30k per-event cap of one
   run, inserted with `generate_series`). One run of the partition job
   leaves 0 of them and keeps the same month's kept rows. On main the row
   prune leaves 5,001.
2. **Retention edges:** a raw leaf whose month ended 89 days ago stays, 90
   days ago goes; a kept month starting 729 days ago stays, 730 goes; the
   flag `analytics_raw_retention: false` keeps a 100-day raw leaf; the drop
   flag off drops nothing.
3. **Swap step on a populated legacy table:** after the step the table is
   partitioned, legacy is attached `FROM (MINVALUE) TO (B)`, row count is
   unchanged, `pg_stat_user_tables.seq_scan` and `idx_scan` of legacy did
   not move during the attach (no validation scan), legacy's three
   indexes are attached to the parent's (no build), the parent has no FK
   and legacy keeps its own. No lock on `users` is taken by the swap, a
   create-ahead run or a drop (`pg_locks` sampled from a second session).
   Rerun is a no-op.
4. **Writes across the swap:** the previous release's insert statement,
   prepared before the swap, succeeds after it; a row before B routes to
   legacy and one after B to the raw or kept leaf of month B; an unknown
   event name lands in kept.
5. **Leftover CHECK:** a forced VALIDATE timeout and a forced attach lock
   timeout both drop the constraint before deferring; a constraint left on
   an unpartitioned table is dropped on the next boot with
   `analytics_partition_swap: false` (cleanup ignores the kill switch).
6. **Unswap:** before B, unswap restores an unpartitioned table with all
   rows; after B it refuses.
7. **Function boundary:** `engram_app` cannot execute either function;
   `engram_maintenance` can; out-of-range `raw_days`, `kept_days`, `ahead`
   and a bad event name raise; create makes exactly 3 months ahead and is
   idempotent; a caller's temp table named `analytics_events` and a
   `public.format` overload planted by another role change nothing; a
   pre-planted `public.analytics_events_y<next>` table makes the run fail
   instead of being attached; a non-UTC session `TimeZone` gives the same
   bounds.
8. **Erasure:** opt-out deletes a user's rows in legacy and in month
   leaves; user delete removes both (legacy by FK cascade, month leaves by
   the explicit delete), including a row inserted after the user row is
   gone (the follow-up job).
9. **Plans:** `PrunePlansTest` and `AnalyticsEventsBrinPlanTest` pin the
   legacy-scoped prune (they change because the query changes, not to make
   bad code pass; the PR says so); a time-bounded Insights query plans
   only the months in its window.
10. **Inventory:** `rls_coverage_test` passes with leaves present (red
    before the P1 change once the test DB is partitioned); a grep test
    finds no leaf name in `lib/`.
11. **Monitor:** the worker emits `months_ahead`; an insert into a range
    with no partition logs SQLSTATE 23514.
12. **Boot grants after the swap:** `prepare_database` runs twice on a
    partitioned schema as a non-superuser migrator without error (red if
    the migrator's membership in `engram_analytics_owner` lacks INHERIT).
13. **Legacy-scoped P1 prune:** with rows older than 90 days in a month
    raw leaf, one prune run deletes none of them and `EXPLAIN` of each
    batch shows no month leaf scanned.

The default test database runs the swap step in the test bootstrap, so the
whole suite runs on prod's partitioned shape (phase 2 G3 rule); the swap
test itself builds its own unpartitioned table. The suite connects as a
superuser, so the role tests use `SET ROLE` (`rls-enforcement-testing-traps.md`).
Rollback-compat: a `ci/rollback-compat/analytics-partitions` pair runs the
P1 release's `EventLog`, Insights reports and prune against the partitioned
schema before P2 merges.

## 8. Cost

- **Storage:** no copy, so 0 bytes at the swap. Empty months cost a few
  pages each (three indexes per leaf). No id index on new rows: about
  30 bytes a row less (est), about 650 KB a day today, about 420 MB a day at
  1M users (est). Steady state at 1M users: raw rows kept about 90-121 days
  instead of growing past the cap without bound.
- **Steady-state footprint (est, not verified; audit F1 mix scaled
  linearly, about 351 bytes a row without the id index):** today about
  8 MB a day, a few GB at two years. At 1M users: raw (56% of 14M, about
  7.8M rows a day) x about 105 days average age = about 290 GB; kept (44%,
  about 6.2M rows a day, 29 points of it the two rollups) x up to 723 days
  = about 1.5 TB. Partitioning bounds the raw side; it does not shrink the
  kept side, which is policy retention. That kept figure is what makes D5
  (product events to PostHog) due before 1M users, and the RDS storage
  alarm and allocated storage need to plan for it.
- **WAL:** the swap is catalog-only (kilobytes); the VALIDATE scan reads
  and writes no WAL. DROP retention removes the delete path's WAL: at 1M
  users about 7.8M raw rows a day (56% of 14M) deleted one by one, plus the vacuum that
  follows, roughly 0.5-1 GB of WAL a day (est, not measured), becomes a few
  kilobytes per month.
- **Vacuum:** dropped leaves leave no dead rows. Old months stop changing,
  so after one freeze vacuum autovacuum skips them, which also eases the
  audit's F11/F13 freeze concern for this table.
- **Prod lock risk:**
  - swap: ACCESS EXCLUSIVE on `analytics_events` for catalog statements
    only (milliseconds once granted). The wait is capped by a 5 s
    `lock_timeout` per try, as many tries as the shared 15 s boot budget
    leaves after VALIDATE (section 3), then the step drops its CHECK and
    defers to the next boot. While
    it waits, `EventLog` flushes queue (rows stay in the buffer; the insert
    has a 15 s timeout) and operator reports wait. Run in the quiet window.
  - VALIDATE: no read or write blocked; about 260 MB of heap read.
  - create-ahead: SHARE UPDATE EXCLUSIVE on the parent; inserts never wait.
    No lock on `users` (no FK on leaves).
  - drop: ACCESS EXCLUSIVE on an old month table (raw leaf) or on the
    parent (whole month), catalog only, 2 s `lock_timeout`, retried daily.
    Inserts into the current month queue at most 2 s behind a whole-month
    drop, once a month. No lock on `users`: with a cloned FK each drop
    would take ACCESS EXCLUSIVE on `users` and stall every auth lookup
    for up to 2 s, about twice a month (section 3, fact 4).
- **Planning:** about 30 leaves at steady state (25 kept months, about 4 raw,
  legacy until 2029). Partition pruning at plan or executor start keeps
  this cheap on PG 18.
- **Money:** none. No new AWS resource.

## 9. Not measured (settle before the step that needs it)

- That the RDS master can create `engram_analytics_owner`, grant itself
  membership with SET and INHERIT, and hand the table to it (PG 16+
  CREATEROLE rules, `maintenance-db-role.md`). Staging first, P1.
- VALIDATE time on prod's 525 MB, cold cache, at most 5 s so two lock
  attempts fit the shared 15 s boot budget (staging copy at prod size). If
  not, see the boot budget fallback in section 3 (not a `NotesRepack`-style
  one-off eval: self-host never runs those).
- The `users` lock claim behind section 3, fact 4 (deduced from the
  Postgres source, not measured): on staging, attach and drop a scratch
  leaf with an FK to a scratch referenced table and read `pg_locks`. The
  design drops the FK either way; this only confirms the reason.
- The delete-path WAL figure at scale (section 8 is an estimate).
- The steady-state footprint at 1M users (section 8 scales today's mix
  linearly; rollups are per user per day and may not).

## 10. Verification query per step (run as the migrator, read-only)

| Step | Query | Expect |
|---|---|---|
| P1 live | `SELECT m.inherit_option, m.set_option FROM pg_auth_members m WHERE m.roleid = 'engram_analytics_owner'::regrole AND m.member = current_user::regrole` | `t, t` (else the next boot after the swap crash-loops, section 4) |
| P1 live | `SELECT has_function_privilege('engram_app', 'analytics_events_create_partitions(int,text[])', 'EXECUTE'), has_function_privilege('engram_maintenance', 'analytics_events_create_partitions(int,text[])', 'EXECUTE')` | `f, t` |
| Before S3 | `SELECT count(*) FROM pg_constraint WHERE conname = 'analytics_events_before_cutover'`; save `SELECT grantee, privilege_type FROM information_schema.role_table_grants WHERE table_name = 'analytics_events' ORDER BY 1, 2` | 0; grant list kept for the after-S3 diff |
| After S3 | `SELECT c.relname, pg_get_expr(c.relpartbound, c.oid), c.relkind FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid WHERE i.inhparent = 'public.analytics_events'::regclass ORDER BY 1` | legacy `FROM (MINVALUE) TO ('B 00:00:00+00')` plus months B..B+2, relkind `p` |
| After S3 | `SELECT relname FROM pg_class WHERE relname LIKE 'analytics_events%' AND relkind IN ('r','p') AND relowner <> 'engram_analytics_owner'::regrole` | 0 rows |
| After S3 | `SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.analytics_events'::regclass AND contype = 'f'` and `SELECT x.indexrelid::regclass FROM pg_index x JOIN pg_inherits i ON i.inhrelid = x.indexrelid WHERE x.indrelid = 'public.analytics_events_legacy'::regclass` | 0 (no parent FK); legacy's three non-pkey indexes listed (adopted) |
| After S3 | the grant query from "Before S3" | identical list |
| After B | `SELECT tableoid::regclass, count(*) FROM analytics_events WHERE inserted_at >= now() - interval '1 day' GROUP BY 1` | rows only in month B's `_raw` and `_kept`, none in legacy |
| Daily | `months_ahead` metric and `SELECT count(*) FROM pg_inherits WHERE inhparent = 'public.analytics_events'::regclass` | `months_ahead >= 2`; count grows by one a month until drops start |
| After S5 | `SELECT c.relname, pg_get_expr(c.relpartbound, c.oid) FROM pg_inherits i JOIN pg_inherits j ON j.inhparent = i.inhrelid JOIN pg_class c ON c.oid = j.inhrelid WHERE i.inhparent = 'public.analytics_events'::regclass AND c.relname LIKE '%\_raw' ORDER BY 1 LIMIT 1` | the oldest raw leaf's month ended less than `raw_days` + 1 day ago |
| Every step | `SELECT count(*) FROM analytics_events WHERE inserted_at >= now() - interval '1 hour'` | non-zero (writes still landing); 0 Loki lines with 23514 |
