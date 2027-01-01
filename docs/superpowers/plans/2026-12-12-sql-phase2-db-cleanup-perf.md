# SQL rework phase 2: prod DB cleanup and performance (plan)

_2026-12-12. Status: DRAFT plan, docs only. Design and measured numbers:
`docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`
(called "the spec"; item ids A1, B2, C3 and so on refer to it). Direction
approved by Todd 2026-12-12; each prod step below still needs its own yes._

## How to read this

- **T1 to T5** are code releases, cut by release-please and deployed with
  Todd's normal release yes. One release can hold several PRs; each PR is
  one reviewable change with its own failing-first test.
- **W1 to W3** are data windows: prod operations (repack, REINDEX) that run
  in the 23:00 to 04:00 UTC quiet window, each after a manual RDS snapshot
  and Todd's yes.
- **S** marks a prod setting or flags PR in engram-infra.
- Each release waits for the previous one to be live and clean for 48 h
  (the "watch") before the next floor raise.
- Rollback floor today: `release-v0.111.0`. Prod: 0.113.0.

## Release train

### T0: now, no code (prod settings and housekeeping)

| Step | Kind | Needs Todd |
|---|---|---|
| Close Engram#2402 (work done: notes TOAST 2 MB, was 2,448 MB) | issue | no |
| Flags PR B: remove `chunk_points_backfill` and `chunks_write_stop` from `service_flags/schema.json` after R5's 24 h watch | S (flags PR) | no (god merges) |
| Turn on `trash_purge` in prod: engram-infra#2192, revert #2193 ready. Before: confirm S3 version-blob delete on staging | S (flags PR) | **yes** (deletes user data) |
| `wal_keep_size` 256 to 64 MB (C9), after the AWS PITR doc check | S (RDS parameter) | **yes** |
| Delete the 12-11 `pre-r5-drop-chunks` snapshot (C10); keep 12-12 for 30 days | AWS | **yes** (irreversible) |
| G1c step 1: remove the `folder_ops` key from both envs' `service_flags.json`, `schema.json` and `tests/test_check_service_flags.sh` (infra first, backend in T1e) | S (flags PR) | no (god merges) |
| G1d: add `name_reads` and the redundant `path_write_stop: true` value to flags PR B (keep `notes_name_unique_build: true`: its code default is false, spec G1d) (`chunks_write_stop` and `chunk_points_backfill` are already in engram-infra#2195) | S (flags PR) | no (god merges) |
| Grafana alert on `age(datfrozenxid)` over 500M (E-F13) | alert | no |
| Read-only checks: D2 attachment GC state in Loki; D3 Qdrant count of points for trashed notes / gone vaults; A1 fleet dead-weight count as the maintenance role | read-only | no |

### T1: slow-query fixes and expands (additive only, no floor raise)

| PR | Items | Kind |
|---|---|---|
| T1a perf indexes | A1 `notes_reconcile_due_v3`; A3 covering UNIQUE `chunk_points (note_id, position) INCLUDE (user_id, token_count, char_end)`; A4 covering unique `name_terms (...) INCLUDE (user_id)`; A5 covering unique `chunk_points (point_id) INCLUDE (note_id, user_id)`; A8 `notes` fillfactor 70 | migrations (BoundedIndexBuild) |
| T1b query shape | A2 head warming by candidate ids; A6 DailySnapshot `count()`, CrdtBloatSweep window, TenantScan keyset; A7 only once the `SET statement_timeout` source is attributed (the tenant path already folds it, `repo.ex:406`). The exact point recount stays (spec A3) | code |
| T1c retention and trash | D1 per-note isolation through a per-note Oban strip job (no new table) + fair discovery; #1509 debounce + zero-chunk marker; D4 `surface_active` 90 d, daily metrics 90 d + monthly rollup | code + small table |
| T1d storage code | C1 stop reading `display_ct` (re-key kept); C2 `NotesRepack` takes a table list; C6 `embedding_cache_pkey` in the daily Reindexer | code |
| T1e old code cleanup (G1) | G1a floor gates (`floors?`, `root_writes?`, `@reads_release`, test levers); G1b fleet reader-level gates (asking side only; the `s5_reads`/`s6_reads`/`writer_level` answers stay, spec G1b); G1c backend half of `folder_ops` (after the T0 infra PR); G1f stale rollback-compat pairs, CI only, keep one as template and keep `chunks-drop/`; archive the dead context docs (spec section 8). Safe with no floor raise: every gate is already constant at floor 0.111.0 and a rollback to 0.113.0 behaves the same. Own tests: the gate-free paths stay covered by the existing write-stop, location and floor tests | code + CI + docs |
| T1f plugin hash dual-write (G1e) | Stop writing the legacy `syncedHashes` format; keep `importHashes`. Plugin repo, own release, independent of the train | plugin code |

Rollback: to 0.113.0, safe (new indexes unused). A per-note strip job
left queued names a worker 0.113.0 does not have; the existing
`ci/rollback-compat/trash-purge` and `check-jobs.py` checks must cover it.
Floor unchanged.

Gate to start W1: T1 live, 48 h watch clean, slow log shows 0 lines for
the A1 to A5 shapes.

### W1: first data window (after T1)

| Step | Gain | Needs Todd |
|---|---|---|
| `note_bodies` repack via extended `NotesRepack` (C2) | ~750 MB (est) | **yes** + snapshot |
| REINDEX CONCURRENTLY: `note_attrs_vault_id_key_id_h_index`, `note_links_pkey`, `note_links_source_note_id_position_index`, `note_attrs_pkey` (C3) | ~235 MB (est) | **yes** |

One table per night if the disk margin is short (spec section 4: a
`note_bodies` repack needs ~8 to 8.5 GB of the ~9.9 GB free, est).

### T2: contract of T1, readers for later stops (no floor raise)

| PR | Items | Kind |
|---|---|---|
| T2a index contract | Drop `notes_reconcile_due_v2`, old `chunk_points_note_id_position_index`; swap `name_terms` and `chunk_points` primary keys onto the T1 covering indexes (NOT NULL check first, `BootStep.exclusive/5`, quiet window); C5 empty stale-link indexes; C8 redundant indexes (not `attachments_folder_ref_live`, kept on purpose) | migrations |
| T2b readers | A9 step 1: embed bookkeeping readers read `note_index_state`, writers write `notes` AND `note_index_state` explicitly; E-F5 step 1: restore rebuilds missing `note_attrs` | code |
| T2c body once, shadow | B1: `crdt_text(state, tail, kind)` NIF inside the existing choke points (`Crypto.decrypt_note_content/2`, `Notes.current_text/3`), projectable notes only, writer passes the text size, shadow compare on a sample (flag `body_from_state` default off) | NIF + code |
| T2d path data | C7 step 1: fresh inventory of `path_*`/`folder_*` readers; paced DataMigration NULLs `path_*` on live notes (kill switch) | data migration |
| T2e test suite shape (G3) | Flip the default test config (`config/test.exs:21-57`) to prod's post-contract schema; keep a small explicit mid-upgrade suite while G2 exists. Fix failures it surfaces, never skip. Must merge before any G2 delete | test config |

Rollback: to T1, safe. Below T1: correct but slower plans. Floor unchanged.

Before T2c can merge: B0 done (decode bench passes on CI/staging, drift
audit 0 mismatches on staging). The prod drift audit runs after T2 is live,
with Todd's yes.

### T3: first write stops (floor raised to T2)

| PR | Items | Kind |
|---|---|---|
| T3a floor | `priv/release_floor` to T2's tag, `release_floor_contains` lines for T2b and T2c, `floor_test.exs` case | `fix(release):` commit |
| T3b writers | A9 step 2: embed bookkeeping written to `note_index_state` only AND the `notes_sync_index_state` trigger narrowed in the same release to `note_live`, `vault_id`, `user_id` and the insert size seed (it is their only writer; spec A9); rollback-compat pair `index-state-write-stop`; E-F5 step 2: trashing a note deletes its `note_attrs` through the shared delete hook | code + migration |
| T3c display unname | C1: remove `display_ct` from the `ChunkPoint` schema, the rotation re-key and the `IdWindows` narrow, and widen `sweep_slice_sums` to every row in the same change (spec C1) | code |
| T3d body read switch | B2: readers derive text from state (flag on, and the code default flips to on), budget reads move to the size column, `content_ct` still written. Only if the prod drift audit read 0 and shadow read 0 mismatches for 7 days | flag + code |

Rollback: to T2, safe (T2 reads and writes `note_index_state` itself, so
the trigger narrowing does not strand it, and the narrowed trigger still
keeps `note_live`; T2 rebuilds `note_attrs` on restore and
no longer reads `display_ct` for display; the rollback-compat run proves
it). Below T2: refused by the floor.

### T4: contracts (floor raised to T3)

| PR | Items | Kind |
|---|---|---|
| T4a floor | floor to T3's tag | `fix(release):` commit |
| T4b notes contract | A9 step 3: drop the 19 bookkeeping columns (the trigger was narrowed in T3 and stays); C7: drop trigger-only columns, `notes_folder*` indexes once `folder_*` readers are gone | migration (boot step); rollback-compat pair `notes-index-cols-drop` |
| T4d display drop | C1: drop `chunk_points.display_ct` and `chunk_points_with_display_index` (catalog only; T3 no longer names the column); rollback-compat pair `display-ct-drop` | migration (boot step) |
| T4c body write stop | B3: saves of projectable notes write `content_ct` NULL; derive hard-wired, flag removed; history encrypts the derived text; DEK rotation, reencode and AAD rebind skip a NULL `content_ct`; rollback-compat pair `body-once-write-stop` (T3 run with no flags file) | code |

W2 (after T4): `chunk_points` repack for the dropped `display_ct` and heap
slack, ~925 MB (est). **Todd yes** + snapshot. It moved from after T3
because the drop needs the floor at T3, the first release that does not
name the column.

W3 (with T4): `notes` repack for the dropped columns and path NULLs; it
also applies the A8 fillfactor 70 (no separate W1 `notes` repack). Gain
~140 MB (est), minus the fillfactor reserve. **Todd yes** + snapshot.

### T5: body drop (floor raised to T4)

| PR | Items | Kind |
|---|---|---|
| T5a floor | floor to T4's tag | `fix(release):` commit |
| T5b body drop | B4: drop `note_bodies.content_ct` (or NULL it on projectable rows while non-projectable notes still need it, see below), only after the in-migration ledger check passes on that install, self-host included (0 live NULL-state, no-tail notes with content); rollback-compat pair `body-once-drop` | migration (boot step) |

Then a `note_bodies` repack (window, **Todd yes** + snapshot): ~1.5 GB (est).

Non-projectable notes (not `.md` or `.canvas`) keep `content_ct` (spec B
item 4), so B4 cannot drop the column outright while any exist: it NULLs
the projectable rows and the repack reclaims them, or the column stays
until those kinds are projectable.

**Decided 2027-01-01: the column stays.** `body_stamp_backfill`
(`Engram.Notes.BodyStampBackfill`) empties it where the state gives the text
back exactly, then the repack reclaims the space. The other notes keep their
text there. No drop migration and no further floor raise.

**Audit gate for both B3 (T4c, #3038) and B4 (T5b, #3039), added 2026-12-21:**
`tail_only` in the prod drift audit is 0, or every such note is explained. A
note with update-log rows and no CRDT state counts there, and its only copy can
be in `content_ct` while every other audit count reads 0.

If the B0 bench or any B gate fails, T3d, T4c and T5 drop out and the rest
of the train ships unchanged (spec section 3 lists the alternatives).

### G2: delete the self-host jump path (decision 15, decided 2026-12-12)

Todd chose option 2: one code path, latest release only for self-host.
Self-host MODE stays (DB-stored settings, the no-Paddle billing path, the
self-host image). Each delete waits for the rollback floor (earliest release
below). G2a, G2b and G2c delete whole files and keep the Ecto migrations, the
`BootStep` framework and everything self-host mode needs.

Precondition: before the first G2 delete ships, the backend repo states the
support policy (latest release only, upgrade release by release) in its
self-host docs (README or self-host doc); the repo is still public.

| Item | Earliest release | Why then |
|---|---|---|
| G2a boot steps for finished contracts (whole files and their tests) | T4 | Floor rule; `BootStep` stays |
| G2b rework data migrations and backfill workers (whole files and their tests) | T4 or T5 | Same; `DataMigrationsRunner` stays |
| G2c dual reads and writes in `Location`, `PathWrites`, `Keys`, marker writers | T4, after T2d has NULLed the `path_*` values | Hot read paths: delete in small PRs with the RLS plan tests green; `path_*` columns stay until T4b |
| G2d rewrite `migrations-playbook.md:155-170` to "self-host supports the latest release; upgrade release by release through each floor" | With the first G2 delete | Same change set as that delete |
| G2e delete or replace `self_host_jump_test.exs` (924 lines) | With the first G2 delete | Same change set |
| G1f `chunks-drop/` rollback-compat pair | T4 | Floor reaches T3 |

### Outside the train (own gates)

- #2655 / #2656: retrieval comparison first, then a version-stamped
  re-embed (Voyage cost, Todd yes with a number).
- #2822: wait for the rename-token metric share; product call on agent
  freshness.
- D2 #1715: revision prefix in vault cleanup and account delete, two-way
  orphan sweep (code PR, can ride T2 or T3).
- D5 events to PostHog: its own design after this effort.
- F10 instance size, F11 partitioning: decisions below; no work planned.

## Summary table

| Item | Gain (number) | Effort | Risk | Needs Todd yes |
|---|---|---|---|---|
| A1 reconcile index matches query | 4.1 s p50 to <50 ms est; ~25% of slow lines | s | low | release only |
| A2 head warming by ids | 2-11 s to <20 ms hourly | s | low | release only |
| A3 chunk_points covering (unique), exact recount kept | 10-14 s to ~0.3 s est (user embed stall) | s | low | release only |
| A4 name_terms covering | cold name search 1.2 s to <20 ms | s | low | release only |
| A5 point_id covering | 418 s/week to ~40 s/week est (display index goes with C1) | s | low | release only |
| A6 crons (snapshot, bloat sweep, TenantScan) | ~20 s to ~5 s nightly est; bounded hourly | s | low | release only |
| A7 `SET statement_timeout` source | not known until attributed (tenant path already folded) | s | low | release only |
| A8 notes fillfactor 70 | HOT 37% to ~55-60% est; +125 MB | s | low | yes (W3 repack) |
| A9 bookkeeping off notes (F3) | ~115k of 153k weekly notes updates gone; ~57 MB | m | medium | yes (floor raises) |
| B body stored once | ~1.5 GB now; ~0.9 TB at 1M est | l | high | yes (drift audit, B2, B3, B4) |
| C1 display_ct retire (read stop T1, unname T3, drop T4) | ~695 MB + ~230 MB slack | m | medium | yes (drop, W2) |
| C2 note_bodies repack | ~750 MB est (partly regrows) | s | low | yes (W1) |
| C3 REINDEX batch | ~235 MB est beyond A's rebuilds | s | low | yes (W1) |
| C4 date-sort indexes | 66 MB if dropped | s | medium | yes (product call) |
| C5 empty stale-link indexes | ~27 MB | s | low | release only |
| C6 embedding_cache_pkey in Reindexer | ~45 MB (regrows) | s | low | no |
| C7 path columns, trigger-only columns (#2523) | ~81 MB est | m | medium | yes (W3) |
| C8 redundant indexes | ~53 MB | s | low | release only |
| C9 wal_keep_size 64 MB | up to ~190 MB WAL | s | low | yes (setting) |
| C10 old snapshot delete | backup storage, ~$2/month | s | low | yes |
| D1 trash purge on + isolation | ~75 MB now; trash stops growing | s | medium | yes (flip) |
| D2 S3 blobs (#1715, attachment GC check) | not measured (1.26 GB in one tenant) | m | medium | yes (bulk delete) |
| D3 Qdrant leftovers (#2172) | not re-measured (~12-13k points in the old count) | s | low | only if large |
| D4 analytics + daily metrics 90 d | ~20% of daily analytics rows; ~220 GB at 1M est | s | low | approved 12-03 (confirm `surface_active`) |
| E-F5 trash drops `note_attrs` (name_terms already do) | ~5% of note_attrs est | m | low | approved 12-03 |
| E-F13 XID alert | early warning | s | low | no |
| F4 checkpoint_timeout 15 min | fewer full-page WAL writes (not measured) | s | low | yes (setting) |
| F10 t4g.large | hit ratio 97.6% to >99.5% est; +$47/month | s | low | yes (money) |
| G1 old code, no decision (floor and fleet gates, `folder_ops`, unread schema keys, plugin hash dual-write, stale rollback-compat pairs) | ~1,600 lines deleted (~180 lib, ~500 tests, ~1,200 CI) | m | low | release only (infra flags by god) |
| G2 old code (self-host jump path; decided 2026-12-12) (dual reads and writes, rework migrations and workers, finished boot steps) | ~10,000 lines (~4,300 lib, ~6,000 tests) | l | high (hot read paths) | decided 2026-12-12 (decision 15) |
| G3 default test suite on prod's shape | tests match prod; deletes tested on the real shape | s | medium (surfaces failures) | release only |

Totals (est): A fixes every 1 s+ shape in the 14-day log except one-off
migrations; C and D free ~2.6 GB of 9.25 GB; B frees ~1.5 GB more.

## Decisions Todd must make (one line each, recommended default in brackets)

1. Turn on the prod trash purge now (engram-infra#2192), with the stall fix following in T1 [yes, now].
2. Repack `note_bodies` now for ~750 MB and again after body-once for ~1.5 GB (two windows) [yes].
3. Body once: build the NIF, run the prod drift audit and 7-day shadow; no prod data change until the read switch [yes].
4. Each floor raise (T3, T4, T5), each after a 48 h clean watch [yes].
5. Each data window W1 to W3 and the final `note_bodies` repack, with a snapshot first [yes, 23:00 to 04:00 UTC].
6. Date-sort indexes (66 MB): keep, or let date-sorted listings sort without them [keep].
7. Add `surface_active` raw events to the 90-day cut (it has a rollup) [yes].
8. `wal_keep_size` 256 to 64 MB once the AWS PITR check passes [yes].
9. `checkpoint_timeout` 5 to 15 min (less WAL, longer crash recovery) [yes, low priority].
10. Log query parameters in the slow log to attribute slow lines [no: it can log user data; log the vault id in the worker instead].
11. Instance db.t4g.large (+$47/month) [no for now; revisit if 1 s lines remain after T1].
12. Partition key for the per-note tables at scale (F11) [decide `user_id` now, build only before a table nears ~100 GB].
13. Delete the 12-11 pre-R5 snapshot [yes; keep the 12-12 one 30 days].
14. Drop `note_links`' surrogate `id` key for `(source_note_id, position)` (~98 MB) [yes, after an `id` reader check].
15. DECIDED 2026-12-12 (Todd): option 2. Self-host upgrade-from-any-old-release promise is killed; self-host mode stays (DB-stored settings, no-Paddle billing, self-host image); self-host is supported on the latest release only. ~10,000 lines of old code (spec G2) go, plus a playbook rewrite and the jump test, after the support policy is in the backend self-host docs.
