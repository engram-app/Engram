# Context Doc: Qdrant disk and memory (prod)

_Last verified: 2027-01-01 (prod numbers; code; Qdrant v1.19.2 source). The
November 2026 breakdown is kept at the end as history._

## Now

Prod (`engram-saas-prod-v3`, mx1: 4 GiB RAM, 16.7 GB volume, collection
`engram_notes`) after the rework. Each point holds at most one vector,
`dense4_512` (512 numbers, 4 bits each, 260 bytes), with a 1-bit copy in RAM.
The 16-bit `dense` and the sparse `keyword` vectors are deleted. Keyword search
runs on kwsearch (Tantivy), a separate service with its own disk.

| Measured 2027-01-01 | Value |
|---|---|
| Points | 1.55M, 19% of them with no vector (`qdrant-empty-points.md`) |
| Segments | 29 |
| Volume used (`kubelet_volume_stats_used_bytes`) | **1.10 GB of 16.7** |
| `engram_prom_ex_qdrant_disk_bytes` | 2.09 GB (file lengths, see below) |
| Memory in use | 457 MB of 4 GiB |
| Process memory, 26 h | average 352 MB, peak 475 MB |

In November the same volume held 9.82 GB. No new per-component split was taken.

## Two disk numbers: which one to trust

**For "how full is the disk", use `kubelet_volume_stats_used_bytes`.** It counts
allocated blocks on the whole volume, the write-ahead log included. Every disk
alert reads it.

**`engram_prom_ex_qdrant_disk_bytes` is not disk use.** It is `total.disk_bytes`
of `GET /collections/engram_notes/memory` (`lib/engram/prom_ex/qdrant.ex`,
`poll_memory/1`). Qdrant adds up the **length** of every segment file
(`memory_stats.rs`: `fs_err::metadata(path)?.len()`), and leaves the write-ahead
log out.

Why it now reads about twice as much:

- Qdrant makes some files at full size before it fills them (`set_len`), and the
  part never written takes no disk. The payload store grows in pages of 32 MiB
  (`DEFAULT_PAGE_SIZE_BYTES`, `lib/blobstore/src/config.rs`), at least one in
  every segment.
- 29 segments x 32 MiB is 0.97 GB of length whatever is in them. The gap is
  0.99 GB. That fits, but it is inferred from the source: nobody has compared
  lengths with blocks on the node.
- So the gap goes by the number of segments, not by the data. In November it was
  about 1.1 GB too, but next to 10.9 GB it looked like a ratio of 0.9. **Do not
  multiply by 0.9 any more.**

The app also uses the gauge's number to size the free space it keeps
(`QdrantLayout.strict_limits/2`). Too high is the safe side there, and today the
fixed minimum of 1 GiB wins anyway.

## How to measure

- Split between components: `GET /collections/engram_notes/memory`. Good for
  shares and for RAM, not for real disk.
- Do not size from `GET /telemetry?details_level=3`: it leaves out payload
  overhead, payload indexes, the 1-bit copy and the id tracker.
- The `engram_prom_ex_qdrant_*` gauges come once per ECS task: `max by`, never
  `sum` (`grafana-qdrant-metrics-per-task.md`).

## Alerts (engram-infra `grafana_alerts_qdrant.tf`, checked 2027-01-01)

Nothing to re-base: the disk and memory rules are shares of the live volume size
and of the package's RAM, or of the limit the app sets from them. By the formulas,
on this node:

| Rule | Fires at |
|---|---|
| Writes refused (app limit, both) | about 93% |
| Full in 3 days / in 1 day | the trend reaches that limit, and use is already over 50% / 60% of it (about 7.8 / 9.3 GB of disk) |
| Disk over 70% | about 11.7 GB |
| Free disk low | under 1.5 GiB free |
| Memory over 70% | about 2.9 GiB |

## Facts that still hold

- **Chunk size is the lever left on points.** It needs a paid re-embed.
- **Going back over 512 numbers needs one too**: the longer vectors are gone.
- **Disk can grow, never shrink** (Qdrant Cloud).
- **int8 vectors with 1-bit copies do not work.** Qdrant stores them as 0..255, so
  every bit of the copy is 1 (measured 2026-10-19).
- **Deleted points** go when Qdrant rebuilds their segment, at the collection's
  `deleted_threshold` (prod reads 10%, the code default is 20%).
- **Per-user sizes in Postgres:** do not loop over users on `chunk_points`. In
  November each count read the whole table and took the database to 41% CPU. Use
  catalog sizes (`pg_total_relation_size`).

## History: November 2026 (before the rework)

1.59M points, 23 segments, 10.94 GB of file lengths, 9.82 GB used.

| Component | File length | Today |
|---|---|---|
| Sparse `keyword` vectors and their index | 5.67 GB (52%) | deleted |
| 16-bit `dense` vectors | 3.43 GB (31%) | deleted, replaced by 4-bit |
| Payload | 1.16 GB | still there, `u`/`v`/`n` only on new points |
| Payload indexes | 0.35 GB | still there |
| 1-bit copy | 0.25 GB | 512 numbers now, so half a point |
| Id tracker, search graph | 0.08 GB | still there |

Keyword search was half the disk, so the rework moved it out. The older
projections for this layout are in this file's git history.

## References

- `qdrant-4bit-vectors.md`, `qdrant-keyword-vector-drop.md`: the two deletions
- `qdrant-empty-points.md`: the 19% that can still go
- `lib/engram/vector/qdrant_layout.ex`: collection config and limits
- engram-infra `docs/context/qdrant-capacity-runbook.md`: what to do on an alert
