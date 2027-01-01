# Context Doc: Qdrant points that hold no vector

_Last verified: 2027-01-01 (code and unit tests; `QdrantEmptyPointsTest` checks the delete filter on CI's real Qdrant under prod's limits). Rehearsed on staging. **Prod is at step 3**: it counts and leaves new ones out (`empty_point_purge`, `empty_point_skip`, both since 2026-12-31), and has deleted none._

## What this is

Only prose gets a meaning vector. Every other chunk (frontmatter, data, drawings,
a typed edit until its dense pass, a floor index) got a point for its keyword
vector alone. Prod dropped those on 2026-12-24
(`qdrant-keyword-vector-drop.md`), so these points hold nothing, answer no
search, and each still takes a dense slot (260 bytes at 4 bits; it was 2 KB at
16). Counted on prod on 2027-01-01: 299,000 of 1.55M, 19%. The disk is no longer
tight (1.10 GB used of 16.7), so this is tidying, not urgent.

| Part | Where |
|---|---|
| Not writing them | `Engram.Indexing.EmptyPoints.skip?/0`, read by the index pass |
| Deleting the stored ones | `Engram.Workers.PurgeEmptyPoints`, hourly at :22 |
| What tells them from a lost point | `chunk_points.no_point` |

All flags are flags-only and default OFF. A deploy changes nothing by itself, and
nothing here calls Voyage.

## How a left-out point is told from a lost one

The daily `OrphanSweep` has a note indexed again, for money, when a chunk row
names a point Qdrant lacks. Nothing already on the row says "keyword only": the
fingerprint is a keyed hash that names no kind, floor and legacy rows have none,
and the kind itself is not stored. So the row says it: `no_point = true`.

- NULL (every row today) means "the point is there, or it is lost". Legacy rows
  and lost dense points are repaired as before.
- The sweep asks for the mark only about ids Qdrant lacks, once after its scan
  and again after its grace wait. The scan itself still reads index pages only.
- A marked row is reused by a keyword-only chunk only, and only while
  `skip?/0`. A dense chunk never takes one. With the switch off again the chunk's
  next pass writes its point back, for free.
- The removal can mark a row an index pass is about to write again. The pass
  keeps the mark (`write_point_rows`).

A chunk that is keyword-only now and dense later is never the same point: dense
and keyword-only fingerprints differ, and the id is made from the fingerprint. The
dense pass creates a new point, whole.

## Flags

| Flag | Value | Effect |
|---|---|---|
| `empty_point_skip` | `true` | Index passes leave the points out |
| `empty_point_purge` | `true` | Logs the count every hour. Deletes nothing |
| `empty_point_purge_confirm` | `"no-undo:engram_notes"` | With the one above: deletes |

`empty_point_skip` is ignored while the sparse store is read or written, and
until the collection's `keyword` vector is gone. Self-host keeps its keywords in
these very points, so nothing changes there.

## Before the flags go on in prod

1. The release with this code runs on EVERY task, workers included.
2. **The rollback floor is at that release** (`rollback-floor.md`, with its commit
   in `priv/release_floor_contains`). An older release does not know the mark:
   its sweep reads every left-out point as lost and has those notes embedded
   again, for money, and its index passes write rows back unmarked. Its own limit
   (it gives up when over 10% of what it scanned is missing) is no protection:
   until the left-out share reaches that it pays, and past it no lost point is
   repaired any more.
3. The three keys are in engram-infra `service_flags/schema.json`.
4. The keyword vector is gone (`GET /collections/engram_notes`).
5. The paid index rebuild is done (see below).

## Run order

Staging first. Each prod step needs its own typed yes.

1. `empty_point_purge: true`. Loki: `empty points counted: N of M hold no vector`.
2. `empty_point_skip: true`. Edit a note that has frontmatter: search finds its
   frontmatter words, and N does not grow.
3. Leave it for a day, past the 11:00 UTC sweep. Loki: `orphan_sweep probed chunk
   points` still says `missing: 0` or its usual few, and there is no
   `orphan_sweep flagged notes for re-index`.
4. `empty_point_purge_confirm: "no-undo:engram_notes"`. The job waits until every
   node has left the points out for 10 minutes, then deletes at most 250 a second:
   299,000 take at least 20 minutes, longer when the disk and optimizer gate
   shuts. Loki: `empty points progress`, then `empty points walked to the end` and
   a count near 0. What is left has no row (the sweep's), was being written, or has
   a row with no text checksum. The next hourly run walks it again.
5. Before the next 11:00 UTC sweep: `VACUUM (ANALYZE) chunk_points` (an admin
   session on the database). Marking 19% of the rows stays under autovacuum's
   default 20%, so nothing else does it, and until then the sweep's index-only scan
   reads the table.
6. Look at the next 11:00 UTC sweep as in step 3. Remove both purge flags.

**The `points-drop` alert may fire during step 4** (`engram-prod-qdrant-points-drop`,
a warning: points under 80% of an hour ago, for 2 minutes). Deleting 299,000 of
1.55M inside one hour leaves about 81%, so about 11,000 other deletes in that hour
(a large vault or account going) are enough to trip it. What to do:

- Before step 4, take the count again. At 20% or more, expect the alert.
- If it fires, compare Loki's `empty points progress` with the fall in
  `engram_prom_ex_qdrant_points`. They match: it is the removal, leave it. The
  alert ends by itself within about an hour of the last delete.
- The fall is clearly larger than what the job deleted: something else deletes
  too. Remove `empty_point_purge_confirm` and look for it (`orphan_sweep`, a
  purge).
- Do not change the alert for this.

If more than a few thousand are left after the first full walk, turn the purge flags off: the pace
counts deleted points, so pages with nothing to delete follow each other unpaced.

## How to stop, and undo

- Remove `empty_point_purge` or its confirmation (an invalid value counts as
  removed), or `empty_point_skip`: the job stops before its next page of 256, once
  the worker has read the flags. It polls them every 60 s, so up to about 15,000
  more empty points go after the flags change.
- Deleted points do not come back by themselves, and nothing needs them. With
  `empty_point_skip` off a note's next index pass writes its own again. $0.
- The marks stay, and stay right. Do not clear `no_point` by hand: the next sweep
  would pay to index those notes again.
- **Putting the keyword vector back** (`qdrant-keyword-vector-drop.md`, "Undo
  after the drop") does not work on left-out points: a keyword refresh updates
  points and answers 404 for a missing one. The points must be written first, with
  the switch off. No function does that yet.

## While the paid rebuild runs

With the flags off its cost, budget and count are what they were. If
`empty_point_skip` goes on meanwhile: keyword-only chunks never cost anything, so
the bill is the same. The rebuild writes fewer points and deletes the old ones as it
goes. Do not start the removal then: it shares the rebuild's queue and gate and
gives the optimizer more to clean. Best order: rebuild, then these flags.

## What the numbers say afterwards

- Points in Qdrant (`engram_prom_ex_qdrant_points`) fall by about 19%, and stay
  below the number of `chunk_points` rows for good.
- Every limit, usage figure and kwsearch check counts `chunk_points` rows, so they
  do not move.
- `engram_prom_ex_indexing_points_written` no longer counts these chunks.

## Not proven

- How much disk and RAM comes back, and when. Qdrant frees a deleted point when it
  rebuilds the segment, by default once 20% of a segment is deleted
  (`qdrant_deleted_threshold`). Prod's collection reads 10% (2026-12-24), so at 19%
  on average most segments pass it. One that holds fewer empty points keeps them
  until more are deleted there.
- The time at prod size.

## Traps

- At boot, jobs run before the flags load. A pass in those seconds writes its empty
  points as before and unmarks their rows. Harmless: the next pass of that note
  leaves them out again, and a purge still on deletes them.
- A row can have a dense fingerprint and an empty point (an old fault). The removal
  marks it, and the note's next edit embeds that chunk, which is the repair.
