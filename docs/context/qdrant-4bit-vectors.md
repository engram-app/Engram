# Context Doc: move the search vectors from 16-bit to 4-bit

_Last verified: 2027-01-01 (code and Qdrant v1.19.2 source; `QdrantTurbo4Test` checks it on CI's real Qdrant)_

## Status: done on prod and staging

| | Searches read `dense4_512` since | 16-bit `dense` deleted |
|---|---|---|
| Staging | 2026-12-25 | 2026-12-25, without the segment cap change |
| Prod | 2026-12-29 | 2026-12-31 (UTC) |

`dense4_512` is the only vector in prod's collection, and there is no way back to
16 bits or more than 512 numbers without a paid re-embed. Prod after it: 29
segments, as before the delete, 1.10 GB of disk used, 457 MB of memory
(`qdrant-disk-breakdown-2026-11-24.md`).

What is left:

- **The `dense4_*` flags are still set on prod and no longer choose anything**:
  with one vector the collection decides (`DenseVectors.read_name/1`). Keep them
  until no backup from before 2026-12-31 is left (such a backup holds both
  vectors). `dense4_oversampling` and `dense4_hnsw_ef` still tune every search.
- **`dense4_create` is not set on prod.** If the collection is lost and made again,
  it gets the 16-bit vector. Set it first: `disaster-recovery.md`.

The rest of this page is the runbook as it was run. Read it for a self-host that
wants the move, or for another size. "Today's search" and "the 16-bit answer" in
it mean the time before the switch.

## What this is

Every Qdrant point stored its meaning vector (1,024 numbers) as `dense`, 16 bits
a number: 2,048 bytes. `dense4_512` was added as a second vector: the first 512 of
those numbers in Qdrant's `turbo4` type, 4 bits each, 260 bytes. The numbers are
copied inside Qdrant's own data: no Voyage call, no cost, no Qdrant upgrade (needs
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
  release before 0.130.0 uses `dense4` for all 1,024 numbers. Each release sees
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
| Compare both on live searches | `Engram.Search.Dense4Shadow` |
| Compare both on stored points of large accounts | `Engram.Workers.CheckDense4` |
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
| 4 | `dense4_read: true` | Searches read the 4-bit vector | Before it: the compare below, read and accepted. After it: p95 latency is accepted, for as long as you want a way back |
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

## Step 4: measure it on live searches first

`dense4_shadow` (a share of searches, 0 to 1, default 0) compares the two
vectors on real searches while users still get the 16-bit answer
(`Engram.Search.Dense4Shadow`). It starts once a search has its answer, uses the
query vector that search already paid for (no Voyage call) and the same filter,
and only emits numbers. It needs steps 1 to 3: without a `verified` fill it does
nothing. Start at `0.05`; `0` is the off switch, within about a minute. Turn it
off once you have read it. It also stops by itself when `dense` is deleted.

**What both are held against (`reference`):**

- `exact`: an exact search on `dense`, for accounts under 25,000 points. It reads
  every 2,048-byte vector the filter matches: at most 51 MB, 0.4 s at 125 MB/s
  (an assumed disk speed, not measured).
- `union`: the two top 10s together, put in order by their exact similarity, a
  lookup of at most 20 points. For accounts of 25,000 points and more, for a size
  that could not be counted, and when the exact search failed. **It cannot show a
  result that both searches miss**, so its numbers read too high. It does show
  which of the two is better, and by how much. Never average the two references
  together.

**What a compare costs Qdrant:** the 16-bit search, the 4-bit one twice (the second
only for its time, `dense4_warm`), then the exact
one or the lookup (or both), and one keyword read for a hybrid search, one after
the other. At most one compare per user in 10 minutes and one at a time, both per
node (two web nodes: twice that). Each request needs a free search slot with one
to spare and ends after 3 seconds (Qdrant gives up at 2). A slot is not a Qdrant
thread: an exact search uses one thread per segment, so it can hold all 4 for its
0.4 s, or up to 2 s on a slow disk. Watch the live search p95 when you raise the share.

| Metric (`engram_prom_ex_search_` before each) | Meaning |
|---|---|
| `dense4_shadow_total{source,outcome,failed,reference,size}` | compares: `ok`, `empty` (no hits), `busy` (dropped, or no free slot), `error`. `failed` names the request that failed: `dense`, `dense4`, `exact`, `scores` (the lookup), or `none`. `ok` with `failed="exact"` used the union instead |
| `dense4_shadow_top10_percent`, `dense4_shadow_top5_percent` `{source,vector,stage,size,reference}` | share of the reference's top 10 (5) also found |
| `dense4_shadow_top1_total{source,vector,stage,size,reference,top1}` | first hit `same` as the reference's, or `different` |
| `dense4_shadow_similarity_per_10k{source,vector,size,reference}` | exact similarity of the 10 hits added up, over the reference's: 10,000 is as good, a missing hit counts 0 |
| `dense4_shadow_milliseconds{source,vector,size,status}` | time of each search, failed ones (`status="error"`) too; `vector` can also be `exact` or `dense4_warm` |
| `dense4_shadow_open_dense4_rank`, `dense4_shadow_open_dense_rank`, `dense4_shadow_open_total{found_by}` | rank of a note the user then opened (11 = not in the list) |

`source`: `live` for a user's search, `check` for a stored point ("Check the large
accounts" below). Series from before this label have none, so ask for live ones
with `source!="check"`, never `source="live"`.
`vector`: `dense` is today's search, `dense4` the 4-bit one. `stage`: `meaning`
is the vector search alone, `fused` is after the keyword half is mixed in,
nearest to what users see. `size`: the account's points, `under_5k`,
`under_25k`, `under_100k`, `over_100k`, or `unknown` (not counted, or the compare
was dropped or crashed before that; a crash is in Loki as `4-bit shadow compare
failed`).

The queries use `max_over_time`, not `increase`: every deploy starts new series,
and `increase` drops the first value of each, which is all there is of a rare
failure. Set `[7d]` to cover the whole compare. A task that was already running
when the range starts counts from its own start.

### Read it in this order

**1. Failures of the 4-bit search.** A search that times out has no quality
number, so nothing below shows it.

```promql
sum by (size, failed) (max_over_time(engram_prom_ex_search_dense4_shadow_total{source!="check", failed!="none"}[7d]))
sum by (size, outcome) (max_over_time(engram_prom_ex_search_dense4_shadow_total{source!="check"}[7d]))
# p95 of each search, failed ones included (2500 also means "over 2500")
histogram_quantile(0.95, sum by (vector, size, le) (max_over_time(engram_prom_ex_search_dense4_shadow_milliseconds_bucket{source!="check"}[7d])))
```

**Speed: read `dense4_warm` against `dense`, not `dense4`.** `dense` reads data the
live search has just loaded; `dense4` is the first to read its own, so it shows a
cold start. `dense4_warm` is the same 4-bit search right after it, on the footing
`dense` has.

```promql
# p95 and mean of the searches that ran, both with their data loaded
histogram_quantile(0.95, sum by (vector, size, le) (max_over_time(engram_prom_ex_search_dense4_shadow_milliseconds_bucket{source!="check", vector=~"dense|dense4_warm", status="ok"}[7d])))
sum by (vector, size) (max_over_time(engram_prom_ex_search_dense4_shadow_milliseconds_sum{source!="check", vector=~"dense|dense4_warm", status="ok"}[7d]))
  / sum by (vector, size) (max_over_time(engram_prom_ex_search_dense4_shadow_milliseconds_count{source!="check", vector=~"dense|dense4_warm", status="ok"}[7d]))
```

A warm search that failed (`status="error"`) is no failed compare and is not in
`failed="dense4"`.

**2. Coverage: `ok` compares per size.** One compare per user in 10 minutes per
node, so one busy account gives at most 12 an hour. That slows it down, it does
not stop it: over a day it can still be most of a size with few accounts. A size with no row was not measured. It did not pass.

```promql
sum by (size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_total{source!="check", outcome="ok"}[7d]))
```

**3. Quality, by vector AND size.** The headline is the first query: `dense4` in
each `size` and `reference`, against the healthy profile under "Go or stop".
`dense` next to it shows how far today's search is from exact. Never read it without `size`: small
accounts are searched almost exactly and hide a loss on large ones.

```promql
# THE number: average share of the reference's top 10 the meaning search finds
sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top10_percent_sum{source!="check", stage="meaning"}[7d]))
  / sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top10_percent_count{source!="check", stage="meaning"}[7d]))
# The same with the keyword half mixed in, nearest to what users see
sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top10_percent_sum{source!="check", stage="fused"}[7d]))
  / sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top10_percent_count{source!="check", stage="fused"}[7d]))
# Closeness in meaning, 1 = as good as the reference
sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_similarity_per_10k_sum{source!="check"}[7d]))
  / sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_similarity_per_10k_count{source!="check"}[7d])) / 10000
# Top 5
sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top5_percent_sum{source!="check", stage="fused"}[7d]))
  / sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top5_percent_count{source!="check", stage="fused"}[7d]))
# Same first hit
sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top1_total{source!="check", stage="fused", top1="same"}[7d]))
  / sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top1_total{source!="check", stage="fused"}[7d]))
# Mean rank of opened notes (lower is better), 4-bit then 16-bit
sum(max_over_time(engram_prom_ex_search_dense4_shadow_open_dense4_rank_sum[7d]))
  / sum(max_over_time(engram_prom_ex_search_dense4_shadow_open_dense4_rank_count[7d]))
sum(max_over_time(engram_prom_ex_search_dense4_shadow_open_dense_rank_sum[7d]))
  / sum(max_over_time(engram_prom_ex_search_dense4_shadow_open_dense_rank_count[7d]))
```

### Go or stop

**Agreed by the owner on 2026-12-28:** top 10 (`meaning`) at 70% or more, and
closeness at 0.975 or more for sizes of 5,000 points and up. The other two rows are
proposed. The switch itself (`dense4_read`) still needs its own yes.

**A healthy 512 does not return the same ten.** The reference is made of all 1,024
numbers. Offline, on 542 questions with known answers over 6,307 chunks
(2026-12-25, `calibrate.py` in the workspace's `reports/2026-12-25-cut-512-check`,
4-bit imitated), 512 numbers at 4-bit gave:

| Notes embedded with | Same top 10 (`meaning`) | Closeness | Right note in the top 5 | Right note in the top 10 |
|---|---|---|---|---|
| lite | 75% | 0.983 | 71.0%, was 72.5% | 77.1%, was 77.3% |
| large | 74% | 0.980 | 72.1%, was 72.7% | 75.8%, was 77.7% |

In the last two columns 512 is 0.2 to 1.8 points lower, each +-1.7 to 1.9, so a
loss of up to about 3.5 is not ruled out. So the live
numbers are held against this profile, not against 100%. They show whether prod
behaves like that test. They cannot show by themselves that users find less.

| | Go: all of these, in every size that has accounts | Stop: any one of these |
|---|---|---|
| Failures | `failed="dense4"` under 1% of at least 300 compares | 1% or more, or clearly more than `failed="dense"` |
| Coverage | at least 400 `ok` compares (about +-1.5 points on the top 10) | fewer: not measured, wait or raise the share. For a size with only a few accounts, decide on that openly |
| Top 10 (`meaning`) | `dense4` at 70% or more | under 70%, once the kind of searches is checked (below) |
| Closeness, sizes of 5,000 points and more | `dense4` at 0.975 or more | under 0.975 |

- `fused` has no limit: it was not calibrated. Expect it above `meaning`, because
  the keyword half is the same in both. Under `meaning` is a reason to look.
- An account far larger than the test has more near-equal chunks, so a lower
  overlap there can be normal. It is still a stop until someone has looked.
- 4-bit alone, at all 1,024 numbers, lost 2.5 points of top 10 on the offline
  large account, over the 2 points allowed before that test. Todd chose 4-bit
  knowing that. If 512 stops here, 1,024 at 4-bit is the way back, with no new
  embedding while `dense` exists.
- `under_5k` has no closeness limit: a healthy 512 reads 0.97 there, or a little
  lower.
- **The kind of search matters.** A healthy 512 finds 74 to 81% of the top 10 on
  natural questions, but 58 to 70% on exact words, names and quoted phrases. Many
  of those can pull a healthy size under 70%, so check that before you call it a
  stop.
- **For 25,000 points and more a pass means "about as good as a healthy 512"**,
  measured on the union only, which reads up to about 4 points high when `dense`
  itself misses many.
- On a stop, leave `dense4_read` off. `dense4_oversampling` and `dense4_hnsw_ef`
  are at their ceilings already, so there is no setting left to raise.

### What the numbers leave out

- Hits are chunks, not notes: two chunks of one note count as two.
- `fused` leaves out the title and folder-name matches, the reranker and the
  spreading of similar results, so it is near the user's page, not equal to it.
  It is missing when the keyword read failed. A search for 5 results is compared
  at 10, which searches a little wider.
- Not sampled: keyword-only searches, and searches whose folder or tag filter
  is applied after Qdrant (too many notes to send as ids).
- The `dense4` time is unfair to the 4-bit vector: the live search has just read the
  same 16-bit data into memory, and nothing else reads the 4-bit one yet. Read
  `dense4_warm`. It is a repeat of the very same query, so it is the best case, as
  `dense`'s time is.
- Opened notes favour `dense`, whose list the user saw. Read them only as a
  warning sign. Blind spots: `keyword-shadow-quality.md`, section B.
- The compares show as `op="shadow_search"` in the Qdrant request metrics, so
  live search latency (`op="search"`) stays clean; the keyword read counts under
  `sparse_search`.

## Check the large accounts

Live searches give accounts of 25,000 points and more too few compares.
`dense4_check: true` (default false) runs `Engram.Workers.CheckDense4` once: the
same compare, with points that are already stored as the queries. Their stored
`dense` vectors are read back, so there is no Voyage call and no cost.

**Run it.** It needs what `dense4_shadow` needs (steps 1 to 3, fill `verified`), and
the property `dense4_check` in engram-infra's `service_flags/schema.json`. An older
release drops the unknown key with a warning and does nothing.

1. Every node runs a release that knows the check: an older web node cannot say that
   it has a search slot to spare, and holds the check until it is gone.
2. Set `dense4_check: true`. It starts with the fill's hourly job, at minute 15 (not
   at 05, 10 and 11 UTC). Loki: `4-bit check started`, with the accounts per size.
3. It ends with one line, `4-bit check ended (<why>)`: `completed`, `time_box` (3
   hours) or `flag_off`, with the compares per size, how many failed, and the
   accounts. `4-bit check waits` means the two vectors cannot be compared yet.
4. Set the flag to false. The next hourly job logs `4-bit check armed again`; only
   then does `true` start a new run. Without that a finished run stays finished,
   also after a deploy or restart.

**To stop it:** `dense4_check: false`. It ends before its next compare, within about
a minute of the flag's change. That also forgets the run.

**What it does.** Per size (`under_25k`, `under_100k`, `over_100k`) up to 100
accounts picked at random, up to 500 compares per size and 200 per account, in
turns, the size with the fewest first. Each takes one random point of the account:

- The point itself is left out of every list, the reference included.
- One `dense` search goes first and is thrown away, so `dense` is loaded as it is
  after a live search.
- It asks for 20 hits, as an ordinary search does (30 on pro), and scores the top 10.
  Qdrant rescores a multiple of that number, so a narrower search would read worse
  and faster than the real one.
- The pick is random, not even: Qdrant picks a segment by all its points, so an
  account's points in a segment where it has few are drawn more often.
- No keyword half (`stage` is `meaning` only), no opened notes, and no use of the
  user's one compare in 10 minutes.

**What it costs Qdrant:** one request at a time, 6 a compare (7 with an exact
search and a lookup), so at most about 9,500 for a full run, with a pause of a
second after each compare. Before each it asks the web nodes for a free search
slot, and Qdrant's disk, queue and optimizer gate; a "no" or a failed compare
holds it for a minute. About 1 to 1.5 hours when a compare takes under a second
(estimated, not measured). The control's exact searches weigh the most: up to 500 of
up to 51 MB each, so up to 25 GB read through the memory of a small node, and each
can hold all 4 search threads for 0.4 to 2 s. Watch the live search p95 while it
runs, and set the flag to false if it climbs.

**When its node stops:** a clean stop loses at most one hop (20 s), which is compared
and counted again. After a hard kill (out of memory) the run stands still until the
job is rescued, up to 60 minutes, and the 3 hours go on.

**Read it against its own control.** A stored point is an easier query than a typed
one: it is a whole piece of text, near its neighbours. So never hold
`source="check"` against `source!="check"`. Hold the two large sizes against
`under_25k` of the same run:

```promql
# Top 10 found, then closeness. under_25k is the control
sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top10_percent_sum{source="check"}[1d]))
  / sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_top10_percent_count{source="check"}[1d]))
sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_similarity_per_10k_sum{source="check"}[1d]))
  / sum by (vector, size, reference) (max_over_time(engram_prom_ex_search_dense4_shadow_similarity_per_10k_count{source="check"}[1d])) / 10000
# Coverage and failures
sum by (size, outcome, failed) (max_over_time(engram_prom_ex_search_dense4_shadow_total{source="check"}[1d]))
# p95 with the data loaded: dense against dense4_warm
histogram_quantile(0.95, sum by (vector, size, le) (max_over_time(engram_prom_ex_search_dense4_shadow_milliseconds_bucket{source="check", vector=~"dense|dense4_warm", status="ok"}[1d])))
```

- **Read `reference="union"` across sizes.** The control is held against both: the
  union, as the large sizes are, and `exact`. A large size that reads clearly lower
  than the control on `union` is worse.
- A union cannot show a hit that both searches miss, so it reads high. The gap
  between the control's `union` and `exact` rows shows by how much there. It can be
  larger on a larger account.
- Compare `dense4` with `dense` inside each size first: there both have the same
  queries and the same reference.
- The limits under "Go or stop" were set on typed questions. Here they are a floor:
  under them is a stop, over them alone is not a pass.
- **A second run adds to the first.** The queries sum every run in their range. Set
  the range to start after the last run ended, or wait until it is out of `[1d]`.
- `busy` counts compares that got no slot. They are tried again and are not in the
  500.
- A size with few accounts rests on those few, however many compares it has.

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
| `segment_cap` | The segment cap could not be lowered (below). Nothing was deleted, and the same order starts its 30 minutes over |

**Raise the rollback floor first**, as for the keyword drop: every release
without `dense4_512` refuses the collection at boot once `dense` is gone, and
stops indexing (`rollback-floor.md`). It is `release-v0.131.2`: 0.130.0 is the
first with `dense4_512`, and before 0.131.2 the daily re-index can charge users.
Every release from there on has the same `DenseVectors` and `QdrantLayout` and
accepts a collection with only the 4-bit vector (read in each tag, 0.131.2 to
0.138.0).

**The flags may stay on.** Only which vector searches read blocks the delete:

- `dense4_shadow` does not count as a use. After the delete a node goes on
  comparing until it reads the collection again, at most about a minute. Such a
  compare ends as `outcome="error", failed="dense"`, in the background: users'
  searches are not touched. After that no compare is sent.
- `dense4_fill` counts the missing points at minute 15 and then does nothing: with
  `dense` gone there is nothing to copy. Before the delete, points it finds missing
  send searches back to 16-bit, which does block it, as it should.
- Nothing adds `dense` again. A boot asks to create the collection, and Qdrant
  answers that it exists; the reconcile only changes settings; `dense4_add` adds
  the 4-bit vector only. A collection that is gone altogether is made new, with
  `dense` unless `dense4_create` is on.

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

### The segment cap

Qdrant sizes a segment by its largest vector, and `max_segment_size` is in KB. So
128,000 KB is 64,000 points while `dense` is there, and 504,000 once only 260
bytes a point are left. The merge optimizer would then join prod's 29 segments
into about three, each a new search graph over some 500,000 points on half a CPU.
From the v1.19.2 source:

- `MergeOptimizer::plan_optimizations` (`lib/shard/src/optimizers/merge_optimizer.rs`)
  joins the smallest segments while the sum of
  `max_available_vectors_size_in_bytes` stays under the cap, and tries whenever
  there are more segments than `default_segment_number` (0 = by CPU, at least 2).
- **The delete starts it itself.** `delete_named_vector` ends with
  `recreate_optimizers_background`, whose last step wakes the new optimizers. A cap
  set after the delete comes after that wake: PATCH 16,250 at once then, which also
  cancels a merge that is running.
- A PATCH of the cap also restarts the optimizers, and cancels an optimization
  that is running. It splits no segment and gives no reason for a new merge.

So the job sends the lower cap (16,250 KB, 64,000 points at 260 bytes, what
`dense4_create` uses), then the delete right after it. Loki and the drop's checks
come before both. It only lowers: a cap that is smaller already stays.

- **With `dense` still there, 16,250 KB is about 8,000 points.** Large segments
  stay as they are. Only new, small ones would not be joined past that, so
  a few minutes, or hours, do no harm.
- **The PATCH fails:** no delete is sent, and the order is not used up.
- **The delete fails:** the next look, 10 minutes later, puts the cap back to
  128,000 (also when it was another number before). If the node died, the hourly
  run does it. An answer that was lost while the delete worked changes nothing: the
  cap already fits.
- Every hourly look compares the cap with the vectors that are there, flags or not,
  also after `done`. So a cap over 16,250 set by hand does not last on a
  collection with only the 4-bit vector.
- Drop the keyword vectors first, as planned: they are larger than 260 bytes, so
  with them the same cap holds fewer points.

**Every node must run the release with Engram#3479 before either drop flag is set,
and prod must not go back below it until `done`.** No check enforces this: an older
worker, 0.138.0 included, deletes without lowering the cap. If that happens, PATCH
`max_segment_size` to 16,250 at once.

Check after `done`: `GET /collections/engram_notes` shows `max_segment_size`
16250, and `segments_count` stays near what it was.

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
- The segment cap over time: prod still has 29 segments a day after the delete, so
  no big merge started then.
- Not written down here: the results of prod's live and large-account compares,
  and the disk peak and time of the fill.

## Traps

- Moving the vector on disk is a call of its own; the add cannot ask for it.
  Until then Qdrant keeps the vector in RAM, so nothing is copied before it.
- Moving an EMPTY vector on disk can still make Qdrant rewrite segments. The
  fill's gate waits for it.
- In the metrics `dense4_512` is a `component` of its own next to `dense`
  (`engram_prom_ex_qdrant_ram_bytes`).
