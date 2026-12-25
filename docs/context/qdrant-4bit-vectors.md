# Context Doc: move the search vectors from 16-bit to 4-bit

_Last verified: 2026-12-24 (code and Qdrant v1.19.2 source; `QdrantTurbo4Test` checks it on CI's real Qdrant; the 512-number vector has not run on staging or prod)_

## What this is

Every Qdrant point stores its meaning vector (1,024 numbers) as `dense`, 16 bits
a number: 2,048 bytes. `dense4_512` is a second vector: the first 512 of those
numbers in Qdrant's `turbo4` type, 4 bits each, 260 bytes. The numbers are copied
inside Qdrant's own data: no Voyage call, no cost, no Qdrant upgrade (needs
1.19.2, prod's version).

- **Size.** `QdrantLayout.turbo4_dims/1` is the one source: 512, or all numbers
  of a shorter vector. `DenseVectors.fit/2` cuts everything sent under the name:
  writes, the fill's copies, search queries.
- **Why a cut works.** Voyage-4 vectors may be cut to their first 512 numbers.
  Many self-host models do not allow that: there, keep the flags off unless the
  model's card says shorter vectors work.
- **No scaling after the cut.** For a cosine vector Qdrant scales to length 1 on
  every write (`NamedVectors::preprocess`) and every query
  (`TurboQueryScorer::new`). `QdrantTurbo4Test` checks both.
- **The size is in the name** because a stored vector cannot be resized, and the
  release before this one uses `dense4` for all 1,024 numbers. Each release sees
  only its own name, so neither sends a wrong size (Qdrant refuses it, 400), also
  while a deploy runs both. For another size, change the constant: the name
  follows, and the same steps run again.

Todd chose 4-bit on 2026-12-23, knowing that the evaluation's fixed rule failed
it on a large account (about 2.5 points of quality lost at `hnsw_ef` 512). He
locked 512 numbers in November (roadmap D5, D16). The size audit of 2026-12-23
put that cut at about 1% of top-5 hits.

Every step has its own flag, all off by default. Each step on prod needs its own
typed yes. Run them on staging first.

| Part | Where |
|---|---|
| Which vector is written, which is read | `Engram.Vector.DenseVectors` |
| Add and fill | `Engram.Workers.FillDense4` |
| Delete the 16-bit one | `Engram.Workers.DropDenseVectors`, on the machinery shared with the keyword drop (`Engram.Vector.VectorDrop`) |

## Before

1. The new keys are in engram-infra's `service_flags/schema.json`. No flags PR
   can set them before that. **Every node runs the release that knows
   `dense4_512` before `dense4_add` goes on**: the release before it would add
   its own 1,024-number `dense4`.
2. **Disk.** The add and the move on disk are refused unless the projected peak
   (used + 0.35x the collection) stays under 80%. Prod was at 71% on 2026-12-22,
   so expect a refusal there until the keyword vectors are dropped
   (`qdrant-keyword-vector-drop.md`, estimated 35% after). Without disk numbers
   (`/sys_metrics` exists on Qdrant Cloud only) a collection of 1 GiB or more is
   refused: check the size on staging first.
3. Extra disk until the delete, estimated for 1.92M points: 0.5 GB of vectors,
   0.12 GB of binary copies (64 bytes each), a second search graph, and dead copies while the
   optimizer catches up. Not measured.
4. **Memory.** The binary copies stay in RAM (`always_ram`): about 123 MB more
   for 1.92M points, 3 points of a 4 GiB node, until the delete. The fill stops 5
   points under the user-write preflight. If it stops for good there, take the
   4-bit vector's memory into account before you raise anything: past the limit
   Qdrant refuses users' writes too.

## The flags, in order

One flags PR each. Wait for the "go on when" before the next one.

| # | Flag | What it does | Go on when |
|---|---|---|---|
| 1 | `dense4_add: true` | Adds the empty vector | Loki has no `the 4-bit vector was not added`, and `GET /collections/engram_notes` shows `dense4_512` with `size` 512 |
| 2 | `dense4_write: true` | Every point write stores both | All tasks have polled it (about 2 minutes) |
| 3 | `dense4_fill: true` | Moves the empty vector on disk, waits 10 minutes, copies the old points | Loki: `4-bit fill verified: points missing the 4-bit vector = 0` |
| 4 | `dense4_read: true` | Searches read the 4-bit vector | Quality and p95 latency are accepted, for as long as you want a way back |
| 5 | `dense_vector_drop`, then `dense_vector_drop_confirm` | **Deletes the 16-bit vectors. NO UNDO** | Loki: `dense vector drop done` |
| 6 | `dense4_create: true` | New collections get only the 4-bit vector | optional, any time after 4 |

Keep 2, 3 and 4 on until the delete is done. Then all of them can go: the
collection decides, and only the 4-bit vector is left.

Tuning, no order: `dense4_oversampling` (1 to 4, default 4), `dense4_hnsw_ef` (1
to 512, default 512) and `dense4_fill_points_per_s` (default 250). The two search
values are also Qdrant's strict-mode ceilings, so they cannot go higher. The
16-bit search keeps its own parameters.

The fill job starts at minute 15 (not at 05, 10 and 11 UTC). At 250 points a
second 1.92M points take at least 2.2 hours, plus every pause of the gate:
over 75% disk, near the memory limit, or while Qdrant's optimizer is behind.

## Turn it back

| When | What | Effect |
|---|---|---|
| Any time before the delete | `dense4_read: false` | Searches read the 16-bit vector again within about a minute. No data work: it was written all along |
| During the fill | `dense4_fill: false` | Stops before the next page. On again within 10 minutes: goes on from there. Later: waits 10 minutes and walks again, past the points it copied |
| Before the delete | `dense4_write: false` | Reads go back by themselves at the first write, and the fill starts over once it is on again. While a fill runs, turn `dense4_fill` off first, in its own PR (see below) |
| Within 30 minutes of `armed` | remove either drop flag | Cancels the delete |
| After the delete | none | A paid re-embed, or a restored backup that loses every write since |

**An image rollback below the first release with `dense4_512`: set
`dense4_add: false`, `dense4_read: false` and `dense4_fill: false` first.** The
older release writes only `dense`, does not take the verification back, and with
`dense4_add` on adds its own 1,024-number `dense4`. When the newer release
returns, turn the fill on and leave the read off until a new `verified` line: its
count finds those points.

## Why no vector is stale or missing

- The copy starts 10 minutes after every node said it writes both vectors. A
  node that stops, a write of one vector, an older release joining, or 10 minutes
  in which the fill did not run, starts that wait over.
- **The one gap left:** the nodes are asked every 20 seconds. If a node starts
  writing only `dense` in the middle of a hop, and its write lands between the
  read of a page and its write (about 0.1 s), on one of that page's 64 points,
  the point keeps a 4-bit vector of its old text until the note is edited or
  rebuilt. No count finds it. Hence: fill off before write off, and before an
  image rollback.
- A page is written with `update_filter`: Qdrant checks each point as it applies
  the write and skips one that has a 4-bit vector by then. So an edit wins over
  the older copy, whatever the order.
- `PUT /points/vectors` never creates a point. One deleted since the page was
  read answers 404 (part of the page may be stored), and the page is read again.
- An upsert replaces the whole point. A node that writes only `dense` therefore
  removes the 4-bit vector, and takes the verification back BEFORE it writes.
- Once verified, and while `dense4_fill` stays on, the points without one are
  counted at minute 15 (not at 05, 10 and 11 UTC). Any found sends searches back
  to 16-bit and starts the fill again. So a write that slipped through is missing
  from meaning searches for an hour, or 3 hours between 09:15 and 12:15 UTC.
- A node that cannot tell which vectors the collection has refuses the write
  while `dense4_write` is on or its flags have not loaded. The job retries, on
  the vectors it already paid for.
- Adding the vector forgets an earlier fill, so a new collection, or one restored
  from a backup made before the add, is never read on an old verification.
- **A backup made after the add but before its `verified` line** has the vector,
  so the old verification stays. Set `dense4_read: false` before the restore, keep
  `dense4_fill` on, and turn the read on only after a new `verified` line.

## The delete

The same rules as `qdrant-keyword-vector-drop.md`, step 2: two flags in two PRs,
a backup less than 24 hours old, 30 minutes to cancel, once only, and the same
answers when it refuses. Flag values:

```json
"dense_vector_drop": {
  "collection": "engram_notes",
  "backup": "<the backup's name>",
  "backup_at": "2027-01-10T21:40:00Z"
},
"dense_vector_drop_confirm": "no-undo:engram_notes"
```

It looks at minute 40 (not at 00, 05, 09 and 10 UTC). Its own refusals:

| Reason | Meaning |
|---|---|
| `dense_vector_in_use` | This node's searches read the 16-bit vector: a flag is off, or the fill is not verified |
| `not_on_disk` | The 4-bit vector was never moved on disk |
| `points_without_4bit` | A count taken at that moment found some |
| `points_not_counted` | Qdrant did not answer the count |

**Raise the rollback floor first**, as for the keyword drop: every release
without `dense4_512` refuses the collection at boot once `dense` is gone, and
stops indexing (`rollback-floor.md`).

**Afterwards 512 numbers are all there is.** Vectors used again (an unchanged
chunk in a rebuild, the average of a merged chunk) are read from `dense4_512` and
written back: no new embedding. Similar notes average it inside Qdrant. Going
back to 1,024 numbers, or any size over 512, is a paid re-embed of everything.

**From step 4 on, more searches compare every vector.** Qdrant's full-scan
threshold (`full_scan_threshold`, 10,000 KB by default) goes by the searched
vector's own size: up to about 39,000 matching points in a segment at 260 bytes,
5,000 at the 16-bit vector's 2,048. Below it the search graph is not used and
`dense4_hnsw_ef` has no effect. Exact, but more work per search. Not measured.

After the delete the threshold for building a graph, also in KB and by a
segment's largest vector, takes about eight times as many points as well.

Afterwards the segment cap, a size in KB, holds about eight times as many points,
because Qdrant sizes a segment by its largest vector: the optimizer may merge
segments, each build taking more RAM. A collection made with `dense4_create` has
the smaller cap from the start (`QdrantLayout.create_params/3`). Decide on
lowering prod's `max_segment_size` before the delete.

## Staging's older `dense4`

Staging has a 1,024-number `dense4` from the release before; prod never had one.
The new release ignores it. Its flags are already on, so `dense4_512` is added,
filled and verified by itself, and searches read `dense` until then. The fill
waits until no older node is left. While a deploy runs both releases, a write by
a new node removes the old `dense4` from that point, so an older node's meaning
searches can miss it for those minutes.

Once every node runs the new release, delete `dense4` to free its disk and
memory, from a remote console on staging: `Engram.Vector.Qdrant.drop_vector(
"obsidian_notes", "dense4", Engram.Vector.Qdrant.server_version())`. Until then the
metrics count its memory under `dense`.

## Not proven

- Search latency on prod's CPU, and at `hnsw_ef` 512 under load.
- The disk peak and the time of the fill at prod size.
- Quality on large accounts beyond the evaluation above.

## Traps

- Moving the vector on disk is a call of its own; the add cannot ask for it.
  Until then Qdrant keeps the vector in RAM, so nothing is copied before it.
- Moving an EMPTY vector on disk can still make Qdrant rewrite segments. The
  fill's gate waits for it.
- In the metrics `dense4_512` is a `component` of its own next to `dense`
  (`engram_prom_ex_qdrant_ram_bytes`).
