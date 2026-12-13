# Context Doc: Measuring CRDT doc bloat — the traps in the numbers

_Last verified: 2026-12-10_

## Status

Working. Telemetry shipped for #1706 (`checkpoint_doc` histograms +
`state_sweep` gauges). Prod answered the question on 2026-10-03: 34.5 MB of
state against 34.2 MB of content (ratio 1.0097), p99 1.57, zero notes over 5x.
The flatten-gate rework (#1707) is closed as not worth doing; these gauges are
the tripwire.

Reopen when any of these holds on the engram-crdt dashboard:
`notes_over_threshold` non-zero and sustained, `bloat_ratio_p99` above ~3, or
`state_bytes_total` above 1.5x `content_bytes_total`.

## Trap 0 — ratio alone flags heavy editing that costs nothing (#2097)

On 2026-10-20 the over-threshold alert fired for one note: 712 checkpoints in
10 hours, 19 KB of state over 3.4 KB of content (ratio 5.7). Each checkpoint
leaves ~27 B of deletion history; that is normal heavy editing and no bytes
worth reclaiming. So `notes_over_threshold` now counts a note only when the
ratio is over 5x **and** the stored state is at least 64 KB
(`Engram.Notes.CrdtBloat.alert_min_state_bytes/0`, the one source of truth).

"Edits" in that issue means **checkpoints**, i.e. `notes.version` bumps, not
keystrokes: the debounce folds many keystrokes into one checkpoint, and REST /
MCP writes bump `version` too. The rate signal for a runaway writer is its own
pair of gauges, `notes_save_rate_over_threshold` (notes written more than
`CrdtBloat.save_rate_threshold/0` = 120 times in the hour) and
`save_rate_max_per_hour`. The sweep computes them in its one aggregate pass:
the ids and versions of notes whose `updated_at` is past the previous sweep,
diffed against that sweep's baseline (`:crdt_sweep_versions` cache,
node-local, 3h TTL). Two consequences:

- No baseline (first run on a node, a run that landed on a different ECS task,
  or a gap over 3h) sends both keys as **nil**, so the gauges keep their last
  value instead of reporting a fake 0. Never omit a key: Peep records 1 for an
  absent one (`Engram.PromEx.StorageTest`); the sweep fills every unmeasured
  gauge with nil, the same for a run before the first window cycle completes. Read them with
  `measured_at_unix` like every other sweep gauge.
- A note first written in this window has no baseline version, so a loop that
  starts mid-hour shows one sweep later.

The gauge is only a count. To find WHICH note fired it, search Loki for
`crdt_bloat_note`: the sweep logs one warning per counted note (same `over`
predicate as the gauge) with HMAC'd `note=` and `user=`, `state_bytes`,
`content_bytes` and `ratio`, capped at 5 notes per account and 10 accounts
per sweep, shared with `crdt_save_loop_note`.

A save loop (a client rewriting a note forever) is what actually costs money.
Alert on the save rate for that, and on the byte-floored count for real bloat.
The save-loop rule is engram-infra#1578; it merges only after #2175 (merged to
main 2026-10-24) reaches prod, or it alerts on a gauge that does not exist yet.

## Trap 0b: an unchanged re-push still bumped `version` (2026-11-18/19)

A REST re-push of the exact same body (`POST /api/notes`) must be a no-op. It
was not, whenever the server had normalised the stored content, because the
"unchanged" check compared the pushed body's hash with the stored hash and the
two never matched:

- **Line endings.** The server stores LF; the plugin hashed (and sent) the raw
  CRLF body. Every Windows note missed.
- **Frontmatter re-rendering.** The CRDT doc keeps frontmatter as keys and
  re-renders it (list style, spacing), so a body that does not round-trip
  byte-identical never matched either.

So every replay was a full rewrite and a `version` bump. Plugin 1.39.3 had an
offline-queue key mismatch that replayed the same POSTs forever (fixed in
plugin 1.40.0, Engram-obsidian PR 712). Result: ~900 version bumps/hour on 12
notes, which tripped the `CrdtBloatSweep` save-loop warning
(`engram-prod-crdt-save-loop`). The save-loop alert was right: it was a real
loop, just one that cost writes, not bytes.

Fix (Engram PR 2672, release 0.90.0), in `lib/engram/notes.ex`:
`pushed_hashes/4` names the push by both its raw and LF hashes;
`same_as_stored?/5` checks those first and, only on a miss for a markdown body
with frontmatter, runs `rendered_hash/3` (one fresh-doc parse of this note,
only on the path that would otherwise do the full rewrite). A match replies
with the stored hash, so the client's base converges and it stops re-pushing.

**Still open:** the 60 s delete-wins guard (#970,
`recent_same_path_tombstone?/3`) does not check the re-rendered hash, so a
re-rendered body pushed inside that window is not recognised as unchanged.

**Rule for any server-side normalisation:** if the server stores a different
byte form than the client sent, every "is this unchanged?" compare must accept
both forms, or an idempotent client becomes a save loop.

### Finding the client behind the loop

Tempo and PostHog `client.address` is truncated to /24 (IPv6 /48) by
`lib/engram/observability/span_scrubber.ex`. A Cloudflare block on that
truncated address matched nothing. Get the real client IP from Cloudflare
GraphQL analytics (`httpRequestsAdaptiveGroups` filtered on host + path +
time window; recipe in the workspace `docs/context/cloudflare-early-hints-504-noise.md`)
and block that.

## Cause: client-id accretion (fixed 2026-12-10)

Not a measurement trap: a real cause of bloat, found 2026-12-10. Every server
write (REST, MCP, web) built its working Yjs doc with a RANDOM client id
(`CrdtBridge.new_doc/0`), so each text-changing save added one client id for
good: a state-vector entry, its own struct section and a delete-set entry,
about 25-29 bytes that GC can never reclaim. Prod then had 66 notes with
1,000-2,500 client ids; one held 73 KB of state for 10 KB of content (7x),
another was at 45x. Reproduced in Yjs: a 1 KB note saved 200 times reaches 7x
with a new client per save and stays at 1.1x with one. The ~27 B per
checkpoint that Trap 0 calls "normal heavy editing" was mostly this.

Fix: server writes that load a stored snapshot mint under one id per note,
`CrdtBridge.server_client_id/1` (`phash2({:crdt_note_server, note_id})`, the
same scheme as the index room's server doc, #2306). Safety rules, each with a
test in `crdt_bridge_test.exs` / `crdt_server_client_test.exs`:

- Only a doc loaded from the STORED snapshot gets the id
  (`doc_from_state/2`). A nil snapshot (new note, legacy row, a row stripped
  or repaired by `PreImageFence.repair`) takes a random id: the server cannot
  know the id's last clock there, and restarting it at 0 would mint ops a
  device already holds and so drops.
- The three-way merge mints under a fresh id when the tail holds server-id
  ops past the snapshot (`outcome="behind_tail"`).
- `guard_server_clock/3` refuses to store a state whose server clock is below
  the stored one (`{:error, {:server_clock_regressed, stored, new}}`,
  `outcome="regressed"`). Both outcomes count on
  `engram_prom_ex_crdt_server_clock_total`; expected 0.
- The link rewriter keeps a random id: it appends to the tail under a
  tail-head fence only, so under the server id it would race a REST write for
  the same clocks.

Residual: a database restore that rolls a note's snapshot back while devices
hold newer server-id ops would let the next server write reuse those ids.
Already-bloated notes stay as they are (no compaction).

## What This Is

`crdt_state_ciphertext` is the largest column in the database and it grows with
edit count, not with note length. The bloat ratio `state_bytes / content_bytes`
is how far the encoded Yjs doc runs ahead of the text it encodes. This doc is
about the four ways that number lies to you, and the cron detail that keeps the
sweep honest.

Code:

- `lib/engram/notes/crdt_bloat.ex` — the eligibility floor
- `lib/engram/notes/crdt_checkpoint.ex` — per-checkpoint (biased) sample
- `lib/engram/workers/crdt_bloat_sweep.ex` — whole-population sweep, hourly
- `lib/engram/prom_ex/crdt.ex` — both sets of metrics
- `test/engram/oban_cron_test.exs`, `test/engram/workers/crdt_bloat_sweep_test.exs`

## Trap 1 — near-empty notes make the ratio lie

Measured on staging 2026-09-18 across 5,277 notes holding CRDT state:

| population | p50 | p90 | p99 | max | over 5x |
|---|---|---|---|---|---|
| unfiltered | 1.07 | 2.00 | 2.00 | 12.75 | 1 |
| content >= 100 bytes (3,345 notes) | 1.02 | 1.15 | 1.62 | 1.77 | 0 |

1,932 notes hold under 100 bytes, most of them a **2-byte Yjs doc**. They pin
p90 and p99 to exactly `2.0`. Read naively that says "10% of notes carry 2x
bloat"; what it actually says is "37% of notes are empty". A flatten gate tuned
against the unfiltered column would be tuned against empty files.

The fix, in three places:

- `Engram.Notes.CrdtBloat.min_content_bytes/0` = **100 bytes**. Deliberately
  generous — real notes have a p50 around 1.1 KB, so it excludes empties and
  stubs without reaching anything a user would call a note.
- `CrdtCheckpoint.emit_doc_stats/3` **omits** the `:bloat_ratio` measurement key
  below the floor rather than zeroing it. `Telemetry.Metrics` skips a metric
  whose measurement key is absent, so the ratio histogram takes no sample while
  the byte histograms still take one. A zero would drag the distribution down
  exactly as the empties dragged it up. Consequence: `bloat_ratio`'s `_count` is
  **lower than** the `state_bytes` / `content_bytes` counts, by design.
- `CrdtBloatSweep` `FILTER (WHERE big)`s its percentiles and publishes
  `notes_measured` as their denominator alongside `notes`. **Byte totals stay
  over the full population** — those bytes are really on disk regardless of how
  small the note is.

## Trap 2 — staging is not a bloat oracle

Staging has 6 users, 9 vaults, average note `version` **1.9**, max 13. That is
e2e churn: notes with about two edits. Tombstone accumulation needs edit
history, so staging **structurally cannot show the bloat the epic is about**.
Its totals: 38.06 MB of state against 37.35 MB of content, ratio 1.019.

Do not read staging as an answer either way. Prod is the only oracle (see
Status).

## Trap 3 — you never need a DEK to size an encrypted column

AES-GCM ciphertext is plaintext-length plus a fixed 16-byte tag
(`Engram.Crypto.Envelope.tag_bytes/0`); the nonce lives in its own column. So
`octet_length(col) - tag_bytes()` is the **exact** plaintext size.

That is why the sweep is one aggregate query — no key material, no plaintext in
memory, no row walk, no per-tenant loop. The tag cancels out of the ratio
anyway; it is subtracted so the reported BYTE totals are true sizes rather than
sizes plus a per-row constant.

This arithmetic fails silently if broken: drop the `- 16` and every gauge is
wrong by a constant per row while still looking entirely plausible. So
`crdt_bloat_sweep_test.exs` asserts `content_bytes_total` **exactly** against
known inputs rather than merely non-zero. Verified by mutation: removing the
subtraction shifted a two-row total from 218 to 250 (16 bytes per row).

## Trap 4 — the checkpoint histogram is a biased sample

`engram_prom_ex_crdt_checkpoint_doc_*` only sees notes that were **opened**, and
re-counts a frequently synced note on **every open**. It describes "notes people
touch, weighted by how often they touch them" — not the database.

Prod, 7 days:

```promql
sum(increase(engram_prom_ex_crdt_room_start_total{job="prometheus.scrape.engram_app"}[7d])) by (source)
```

A 7-day window ending in the 2026-09-14 room storm read `source="handshake"`
**2,726** vs `source="edit"` **17**. That was the storm, not steady state; the
fleet baseline is 8-142 room starts/day. Either way a p99 over the live
histogram needs weeks of samples before it means anything.

That bias is the entire reason `CrdtBloatSweep` exists as the unbiased
counterpart: one pass over every stored note, `last_value` gauges (the
percentiles are already computed server-side over the true population;
re-bucketing them would only lose precision).

### Grafana datasource gotcha

The Prometheus datasource **uid** is `grafanacloud-prom`; its **name** is
`grafanacloud-calmeucalyptus520-prom`. Both survived the 2026-09-26 move to
self-hosted Grafana. Dashboards reference it by *name*. Query it by uid.

Query the sweep gauges over a 14d window: use a step of at least 1h (the cadence)
or the panel aliases to gaps.

## Cron placement

`10 * * * *`: hourly, at :10 (`config/config.exs`).

**The cadence is not about freshness of the data.** These are `last_value`
gauges, which live only on the node that ran the job. An ECS task replacement
clears them, so the cadence is the worst-case "No data" gap after a deploy:
1h. The query is ~23ms on staging and extrapolates to ~4-5s at 1M notes, a
seq scan of the heap only, never the TOAST side table, because `octet_length`
reads the raw datum size off the pointer without detoasting.

Since 2026-12-12 (12-03 audit F7; prod ran the whole-table aggregate in 1.6
to 2.5 s) each run reads only the next 50,000 `note_index_state` rows from a
persisted cursor (`maintenance_cursors`, `crdt_bloat_sweep:window`) and adds
them to the cycle's totals. Every run re-publishes the last COMPLETED cycle
(`crdt_bloat_sweep:cycle`), so a deploy still gets gauges back within the hour,
but `measured_at_unix` is when that cycle completed: at ~300k rows a cycle is
~6 runs, so it reads up to ~6 h normally and grows with the table. Every run
also sends `last_run_at_unix` (heartbeat; alert on this, ~1h normal) and
`cycle_rows_read` (rows read so far in the open cycle, 0 on the run that
completes one). A cycle of several
windows reports p50/p90/p99 from 1% log buckets (within ~0.5%); counts, byte
sums and the max stay exact. Before the first cycle completes after a deploy
of this change, no bloat gauge is written.

`Engram.ObanCronTest` asserts that no two cron entries share a minute of the
day. `slots/1` expands every expression to its full set of minutes-of-day, so
a sub-hourly entry expands across all 24 hours and one set intersection
covers every pair. All entries share the 2-slot `maintenance` queue and one
database; a collision shows up as a timeout in whichever worker lost, pointing
at the worker instead of at the schedule.

## Gotchas

- The sweep **refuses** (`{:error, :tenancy_unsafe}`) when RLS is enforced and
  no maintenance pool is configured. `notes` carries RLS, so the query would
  return zero rows and "0 notes, ratio 0" is indistinguishable from a healthy
  empty database — a lying oracle whose gauges would be believed. Same guard and
  reasoning as `Engram.Workers.OrphanSweep`.
- The checkpoint flatten is gone (#958, 0.60.1): it minted a rival lineage.
  The sample is the stored state; there is no pre/post-flatten distinction.
- `@bloat_threshold` (5) in the sweep must match the `le` bucket on the `>5x`
  panel of the engram-crdt dashboard. Changing one without the other makes them
  disagree silently.
- No `note_id` / `vault_id` / `user_id` metadata anywhere here — unbounded
  labels, per the 2026-07-02 cardinality audit. The distribution *is* the answer.
- `measurements` is a spelled-out `@type` rather than `map()` so **dialyzer**
  catches a key renamed in one place and not the other. It does **not** catch a
  measurement added with no matching PromEx gauge — nothing does. Four lists
  must be edited together by hand: the map in `measure/0`, the `@type`, the
  `last_value` list in `Engram.PromEx.Crdt`, and the hardcoded key list in
  `Engram.PromEx.CrdtTest`. The two save-rate keys are `optional` in the type
  because they are omitted without a baseline.
- `CrdtBloatSweep.measure_and_emit/0` is public so the sweep can be run by hand
  without waiting for a cron slot — and it carries the tenancy guard **itself**
  for that reason. The guard used to live in `perform/1`, which left the
  advertised hand-invocation route bypassing it: one `iex` call on a misconfigured
  SaaS node writes `notes=0, ratio=0` into gauges that never expire.
- The sweep gauges are `last_value` per ECS task, and two tasks hold readings
  from different runs. Aggregate with `max`, never `sum`.
- A **frozen** sweep is invisible on the value panels: `last_value` never
  expires, so a job that has been failing for a week serves its last reading and
  `absent()` cannot see it, because the series is still there.
  `measured_at_unix` exists only so `time() - it` can. Alert on the age, never
  on the values.
- `bloat_ratio_max` and `notes_over_threshold` are computed over
  `notes_measured`, so they exclude sub-floor notes. A note written then fully
  emptied scores the highest ratio in the database and is deliberately not in
  either — its ratio is Yjs framing over nothing, not tombstone accumulation.
- The dashboard's checkpoint-rate panel must read `…_state_bytes_count`, not
  `…_bloat_ratio_count`. The ratio is omitted below the floor, so its count runs
  ~37% low (staging) and is not the checkpoint count.

## References

- Issues: #1706 (this telemetry), #1707 (flatten-gate rework, closed),
  #609 (history + trash epic — `state_bytes_total` vs `content_bytes_total` is
  its reclaimable-storage estimate)
- `docs/context/crdt-room-lifetime-and-drain.md` — where `room_start{source}`
  comes from
