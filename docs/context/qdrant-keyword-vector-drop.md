# Context Doc: stop writing, then drop, Qdrant's keyword vectors

_Last verified: 2026-12-22 (code, Qdrant v1.19.2 source, CI's real Qdrant; not yet run on staging or prod)_

## What this is

Once searches read keywords from kwsearch, the sparse `keyword` vector on every
Qdrant point is dead weight: about half of the collection's disk
(`qdrant-disk-breakdown-2026-11-24.md`). Two steps remove it:

1. **Stop** (reversible): the `keyword_sparse_write: false` flag.
2. **Drop** (NOT reversible): `Engram.KeywordStore.drop_sparse_vectors/1`.

Each step on prod needs its own typed yes. Run both on staging first.

## Step 1: stop the writes

Flag `keyword_sparse_write` (boolean, default true = written). It is ignored
unless `KeywordStore.read/0` is `:tantivy`, so the store that searches read is
always written. Self-host (no kwsearch feed) is never affected.

What it covers: every keyword write goes through `KeywordStore.index/3` (each
index pass: new notes, edits, imports, first sync, reconcile re-embeds, the
version rebuild, floor and merged notes) or `KeywordStore.upsert/3`
(`Indexing.resparse_note/2`: keyword version bumps, DEK rotation). Both skip the
sparse store. The kwsearch feed is written as before.

What stays the same:

- **Points.** A keyword-only chunk still gets its Qdrant point, with an empty
  vector map. OrphanSweep re-indexes a note whose chunk rows name a point Qdrant
  does not hold, so leaving those points out would rewrite them forever.
- **Repair sweeps.** None of them looks at the stored vector. They compare
  Postgres stamps (`embed_hash`, `chunker_version`, `keyword_version`) and point
  ids. A keyword refresh still runs, feeds kwsearch and stamps the note.
- **Voyage.** Chunk fingerprints do not cover the keyword vector, so neither
  flip re-embeds anything.
- **MMR, excerpts, counts.** They read the dense vector, Postgres text and
  point ids. A keyword-only hit already had no dense vector.

What changes for users: with kwsearch down there is no Qdrant fallback. Hybrid
search answers without keyword results, keyword-only search answers 503
`keyword_search_unavailable`. The shadow compare stops too.

**Undo before the drop:** set the flag to `true` (or move `keyword_read` back to
`sparse`, which resumes the writes by itself). Notes written in between hold no
keyword vector in Qdrant until refreshed, see "Undo after the drop", step 3, for
those notes only.

## Step 2: drop the stored vectors

**There is no undo.** Getting them back means rewriting every note's keyword
vector from Postgres. The other way back is restoring a Qdrant backup, which
loses every write since.

### Before

1. `keyword_read` is `tantivy` and has served without fallbacks for as long as
   you want a way back. After the drop kwsearch is the only keyword index.
2. `keyword_sparse_write` has been `false` on every node for at least 10
   minutes, so no job still holds a keyword vector. (A late write is refused
   with a 400 and retried, which can re-embed that note.)
3. Every task runs a release with this feature. **Rollback limit: after the drop,
   the first release that is safe to roll back to is the first one containing
   this feature** (expected 0.120.0, the Thu 2026-12-24 cut; confirm that its
   changelog lists "keyword write stop"). Every older release, 0.119.x and
   below, refuses the collection at boot (`incompatible_collection_schema`),
   stops indexing, and still writes the dropped vector. Raise the deploy floor
   to that release BEFORE the drop. To go below it anyway, first create the
   vector again ("Undo after the drop", step 1).
4. A Qdrant backup exists from after step 2.
5. Collection green, optimizer ok, no bulk job running (rebuild, keyword refresh).

### Do it

From any one task, `<rpc>` as in `index-version-self-heal.md`:

```elixir
# Read only. Expect {:tantivy, false} on a web AND a worker task.
IO.inspect({Engram.KeywordStore.read(), Engram.KeywordStore.sparse_written?()})
# The drop. The argument is the collection's name, typed out.
IO.inspect(Engram.KeywordStore.drop_sparse_vectors("engram_notes"))
```

`:ok` = done (also when it was already gone). It refuses with:

| Answer | Meaning |
|---|---|
| `:sparse_store_in_use` | This node still writes or reads the vectors. Fix the flags. |
| `{:confirm_with, name}` | Wrong collection name. |
| `{:qdrant_version, v}` | Below 1.19.0 a restart after the drop could lose points (qdrant#9105). |
| `:prevent_unoptimized` | On 1.19.2 the delete can hang the server for good with that setting on (qdrant#12140, fixed in 1.20.4). We never set it. |
| `:collection_unreadable` | Qdrant did not answer. |

A timeout does not mean it failed: read the collection, then run it again (it is
idempotent).

### What Qdrant does (`DELETE /collections/{name}/vectors/{vector}`)

From the v1.19.2 source (`lib/segment/src/segment/vector_name_ops.rs`,
`delete_vector_name_impl`) and `QdrantKeywordVectorDropTest` on CI:

- **Disk comes back during the call.** Each segment deletes its own
  `keyword` storage and index directories. No segment is rewritten. Qdrant's
  general docs say deleted data goes when the optimizer rebuilds segments; that
  is about points, not about this call.
- **Extra disk needed: none** beyond a small state file per segment. A segment
  that is being optimized at that moment keeps its files until that one
  optimization ends, hence "collection green" above.
- **Points stay**, including those left with no vector at all. The empty dense
  slots of keyword-only points are not freed.
- **Load:** each segment is write-locked while its files are unlinked, so
  searches on it wait and other writes queue. Expected short; not measured at
  prod size. Do it in a quiet hour and watch search p95.
- If a directory cannot be removed, Qdrant logs a warning and goes on, and that
  segment's bytes stay. Check the disk.

Estimate for prod on 2026-12-22 (1.92M points): 5.67 GB measured at 1.59M
points gives about 6.8 GB of file lengths, about 6.1 GB of real disk (files
measure 0.9 of their length). 11.88 of 16.73 GB (71%) would become about 35%.

### How to stop

Before the call: do nothing. Once Qdrant accepted it, it cannot be stopped or
undone, and nothing keeps running afterwards that would need stopping.

### After

- Disk: `GET /collections/engram_notes/memory`, `sparse_vectors` is empty, and
  `kubelet_volume_stats_used_bytes` fell.
- Points count unchanged; a hybrid and a keyword search answer; one edited note
  gets indexed.
- With the vector gone, the app ignores both flags in the other direction
  (`Qdrant.keyword_vector?/1`, checked once a minute per node while the feed is
  on): reads stay on kwsearch and writes stay stopped, so merging an old revert
  PR cannot take search or indexing down. `KEYWORD_FEED=off` is NOT covered:
  the app then refuses the collection. Keep the feed on.

## Undo after the drop

1. Create the vector again, empty:
   `PUT /collections/engram_notes/vectors/keyword?wait=true` with
   `{"sparse": {"modifier": "idf"}}`. The next boot moves its index on disk.
2. Set `keyword_sparse_write: true` and wait a minute.
3. Clear `keyword_version` on every live note, per tenant, in batches (a prod
   data step, own yes), then `ReconcileEmbeddings.request_version_check/2`. The
   paced sweep refreshes each note (`RefreshKeywordVectors`). $0 at Voyage.
4. Only when no note is left with a NULL stamp, move `keyword_read` to `sparse`.

Cost: no money. Time: estimated 12 to 24 hours for about 370,000 notes. Basis:
the 2026-10-30 sweep did about 7,800 notes in 15 minutes with the disk gate
shutting on and off. Not measured end to end. Disk: the ~6.1 GB comes back, plus
dead copies; the sweep pauses itself at `rebuild_max_disk_percent`, so check the
arithmetic in `index-version-self-heal.md` first.

## Traps

- Flipping `keyword_read` to `sparse` after a stop but BEFORE a drop is accepted,
  and searches then miss the keywords of every note written since the stop.
- A `PUT /points/vectors` naming a vector the collection lacks answers 400 but is
  still in Qdrant's write-ahead log, and applies on a later restart if the vector
  exists by then (qdrant#12268, open). Harmless here: same content, same keys.
- `QdrantLayout.diff/2` leaves `sparse_vectors` out of its PATCH once the vector
  is gone. Qdrant refuses a PATCH naming an unknown vector, dense settings in the
  same request included.
