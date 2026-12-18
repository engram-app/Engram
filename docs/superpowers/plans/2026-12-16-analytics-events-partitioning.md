# analytics_events: monthly partitions with DROP retention (plan)

_2026-12-16. Status: DRAFT plan, docs only. Design and reasoning:
`docs/superpowers/specs/2026-12-16-analytics-events-partitioning-design.md`
(called "the spec"). Resolves item 2 of Engram#3005. Todd approved going
ahead with the plan on 2026-12-16; each prod step below still needs its
own yes._

## How to read this

- **P1 to P3** are code releases cut by release-please and deployed with
  Todd's normal release yes. **P4** is a cleanup release about two years
  out (or when D5 moves product events to PostHog).
- **S** marks an engram-infra flags PR (`service_flags.json`); god merges
  flags PRs that only stage a default.
- Each step waits for the previous one to be live and clean for 48 h.
- Placement in the SQL phase 2 train: P1 can ride T2 or T3 (additive,
  no floor raise). The P2 swap uses a 23:00-04:00 UTC window like W1-W3
  but needs no repack disk margin. P3 must be live, and its flag on,
  before the first raw month expires (about 2027-05-30 with B = 2027-02-01).
- Chosen conversion: attach the live table as the legacy partition (spec
  section 3, option A). No copy, no dual-write, no backfill.

## P1: expand (additive, no floor raise)

| PR | Items | Kind | Failing-first test |
|---|---|---|---|
| P1a owner role, create function, worker | `engram_analytics_owner` (NOLOGIN) in `prepare_database/0` and a role-guarded migration; `CREATE` on `public`, membership for the migrator; function `analytics_events_create_partitions(ahead, raw_events)` SECURITY DEFINER, `search_path = ''`, `TimeZone = 'UTC'`, every name qualified, partitions found via `pg_inherits`, `EXECUTE` to `engram_maintenance` only; returns zeros while unpartitioned; `Engram.Workers.AnalyticsPartitions` daily cron plus boot run, `ahead = 3`, telemetry `months_ahead` (no-op until the swap, so every rollback target keeps creating months) | migration + release code + worker | function boundary test (spec 7.7): app role denied, maintenance allowed, bad input raises, temp-table and `public.format` shadowing ignored |
| P1d explicit erasure | The `users` row delete in `Accounts.Lifecycle` also deletes the user's `analytics_events` rows, plus a one-minute Oban follow-up (the parent will carry no FK, spec section 5) | code | spec 7.8 on a fixture whose `analytics_events` has no FK |
| P1b legacy-scoped prune and logging | `AnalyticsEventsPrune`: outer DELETE in both sweeps adds `inserted_at < cutoff` and, when partitioned, `inserted_at < B` (B read from legacy's bound; in P1, not P2, so P1 stays a safe rollback target after B + 90 days, spec section 6); `PrunePlansTest`, `AnalyticsEventsBrinPlanTest` pin the new plans; `EventLog.insert/1` logs the SQLSTATE in `analytics events not stored` | code | on a partitioned fixture with rows older than 90 days in a month leaf, the prune deletes none of them and its plan reads no month leaf; insert into an unpartitioned range logs 23514 |
| P1c inventory | `rls_coverage_test` reads relkind `r` and `p` and skips `relispartition`; grep test: no leaf name in `lib/` | test infra | red on a test DB with one attached leaf |

Staging check (before P1 ships to prod): the RDS master creates the role,
grants itself SET and INHERIT (in `prepare_database`, before its
`GRANT ... ON ALL TABLES` list, or every boot crash-loops once the table
changes owner: spec section 4), and can `ALTER TABLE ... OWNER TO
engram_analytics_owner` on a scratch table (spec section 9).

Rollback: to the previous release, safe (nothing reads the function).
Gate to P2: 48 h clean.

## P2: the swap (floor raise to P1 merged before the flip)

| PR | Items | Kind | Failing-first test |
|---|---|---|---|
| P2a swap boot steps | `AnalyticsPartitionSwap` (kill switch `analytics_partition_swap`, default on; its CHECK cleanup runs whatever the switch says) and `AnalyticsPartitionUnswap` (`analytics_partition_unswap`, default off), spec section 3; parent has no FK; test bootstrap runs the swap so the suite is on prod's shape | boot steps | spec 7.3 (no scan, indexes adopted, no `users` lock), 7.4 (old statement across the swap, routing), 7.5 (CHECK never left behind, also with the switch off), 7.6 (unswap before and after B) |
| P2b monitor | Grafana alert `months_ahead < 2` for 24 h or no success in 48 h; Loki alert on SQLSTATE 23514 | alert | creates exactly 3 months once partitioned, idempotent; emits `months_ahead` |
| P2c rollback-compat | `ci/rollback-compat/analytics-partitions`: P1's `EventLog`, Insights reports and prune against the partitioned schema, including month leaves holding rows older than 90 days | CI | the pair fails if a P1 path breaks or P1's prune reads a month leaf |

| S step | When | Needs Todd |
|---|---|---|
| S1: `analytics_partition_swap: false` in prod flags | merged before P2 deploys | no (god merges) |
| S2: `analytics_partition_unswap: true` in prod flags, opened green, not merged | with S3 | only if used |
| S3: `analytics_partition_swap: true`, then force a new ECS deployment in 23:00-04:00 UTC | P2 live 48 h; `priv/release_floor` raise to P1 or later merged; spec section 10 "Before S3" queries pass | **yes + manual RDS snapshot** (verified `available`) |

Staging run (before S3): swap on a staging copy at prod size; VALIDATE
must take at most 5 s cold so two lock attempts fit the shared 15 s boot
budget (else the spec section 3 fallback is decided before P2 merges); the previous release inserts
across the swap with no error; unswap and re-swap once.

Watch after S3: `analytics_partition_swap done` logged once; `months_ahead =
3`; 0 lines with 23514; operator reports unchanged. Then B passes: rows
appear in month B's leaves (count by leaf, raw share about 56% by the audit F1 mix, not verified for today's mix; spec section 10 queries), legacy
stops growing.

Rollback:
- before B: merge S2 and redeploy (catalog-only undo);
- after B: code-only rollback to P1 or later, shape stays. The floor
  raise to P1 is a precondition of S3: older releases run the unscoped
  prune (every batch reads every month leaf, no `id` index there) and have
  no create-ahead (spec section 6).

Gate to P3: 48 h clean after B.

## P3: DROP retention (contract of the row prune for new data)

| PR | Items | Kind | Failing-first test |
|---|---|---|---|
| P3a drop retention | New function `analytics_events_drop_partitions(raw_days, kept_days)` (same hardening as P1a): drops raw leaves at month end + `raw_days`, whole months at month start + `kept_days - 7`, legacy at B + `kept_days`; the worker calls it only when `analytics_partition_drop` (code default on) is true; `analytics_raw_retention: false` passes 730. A rollback to P2 stops drops because P2 never calls it | new function (migration) + worker | spec 7.1 (the 35,001-row cap test; on main 5,001 rows remain) and 7.2 (edges) |
| P3b report edge | Insights returns `events_since` (oldest kept month start) and clamps the 730-day window to it | code | a 730-day report marks the dropped edge unknown |

| S step | When | Needs Todd |
|---|---|---|
| S4: `analytics_partition_drop: false` in prod flags | merged before P3 deploys | no (god merges) |
| S5: `analytics_partition_drop: true` | the week before the first raw leaf qualifies (about 2027-05-30) | **yes + manual RDS snapshot** |

Watch after S5: the first `analytics_partitions dropped=1` names month B's
raw leaf; kept leaf and legacy untouched; Insights 90-day reports unchanged.

Rollback: flag off (S5 revert, pre-built) stops further drops; a dropped
leaf returns only from the snapshot or 7-day PITR.

## P4: cleanup (about 2029-02, or when D5 lands)

Once the function has dropped legacy: delete the legacy row-prune code
paths, the swap and unswap steps and their flags, and the rollback-compat
pair. Release only.

## Summary table

| Release | Step | Lock | Data change | Needs Todd |
|---|---|---|---|---|
| P1 | role, function, safe prune, logging, inventory | none beyond a migration | none | release only |
| P2 | swap and create-ahead code, flag off | none | none | release only |
| P2 + S3 | prod swap | ACCESS EXCLUSIVE, catalog only, 5 s cap x3 | none (B is in the future) | **yes + snapshot**; floor to P1 merged first [yes] |
| P3 | drop code, flag off | none | none | release only |
| P3 + S5 | prod DROP retention on | 2 s cap per drop, daily | raw leaves past 90 days, months past 730 | **yes + snapshot** |
| P4 | cleanup | none | none | release only |

## Decisions Todd must make (one line each, recommended default in brackets)

1. Run the prod swap (S3) in a 23:00-04:00 UTC window after P2 is live 48 h, with a snapshot first [yes, early January so B = 2027-02-01].
2. Raise the rollback floor to P1 before the swap; S3 does not run without it [yes].
3. Turn on DROP retention (S5) before the first raw month expires, with a snapshot first [yes, week of 2027-05-24].
4. Monthly raw leaves (raw rows kept 90 to about 121 days) rather than weekly (90 to 97 days, four times the partitions) [monthly].
