# Context Doc: stop writing, then drop, Qdrant's keyword vectors

_Last verified: 2026-12-22 (code and Qdrant v1.19.2 source; `QdrantKeywordVectorDropTest` checks it on CI's real Qdrant; not yet run on staging or prod)_

## What this is

Once searches read keywords from kwsearch, the sparse `keyword` vector on every
Qdrant point is dead weight: about half of the collection's disk
(`qdrant-disk-breakdown-2026-11-24.md`). Two steps remove it:

1. **Stop** (reversible): the `keyword_sparse_write: false` flag.
2. **Drop** (NOT reversible): `Engram.KeywordStore.drop_sparse_vectors/2`.

Each step on prod needs its own typed yes. Run both on staging first.

## Step 1: stop the writes

Flag `keyword_sparse_write` (boolean, default true = written). It is ignored
unless `KeywordStore.read/0` is `:tantivy`, so the store that searches read is
always written. Self-host (no kwsearch feed) is never affected.

**Before setting it on prod: set `KEYWORD_READ=tantivy` in the prod env**
(engram-infra `main/envs/prod/kwsearch.tf`; unset on 2026-12-22, own yes, it
restarts the tasks) and check that every task runs with it. A node that has not
loaded its flags yet reads the env default. Unset means `sparse`: such a node
searches Qdrant and silently misses every note written since the stop.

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
  ids. A keyword refresh still runs and feeds kwsearch. It, like an index pass,
  then stamps `keyword_version` NEGATIVE (`-4` = encoding 4, in kwsearch only,
  `Engram.KeywordStore.SparseGap`). While the writes are stopped that counts as
  current, so no sweep loops on it.
- **Voyage.** Chunk fingerprints do not cover the keyword vector, so neither
  flip re-embeds anything.
- **MMR, excerpts, counts.** They read the dense vector, Postgres text and
  point ids. A keyword-only hit already had no dense vector.

What changes for users, from the stop on (not only after the drop): during a
kwsearch outage there is no Qdrant fallback. Hybrid search, the default, answers
by meaning only, and **nothing tells the user** that exact words were not
searched. Keyword-only search answers 503 `keyword_search_unavailable`. The
shadow compare stops too.

**Undo before the drop:**

1. Set the flag to `true`. KEEP `keyword_read` on `tantivy`: moving it to
   `sparse` now also resumes the writes, but searches would at once read the
   vectors that are missing or wrong.
2. Wait. A negative stamp is now behind, so the notes whose write was skipped
   are refreshed, and only those: edited or created since the stop, plus every
   note of a user whose DEK was rotated since (their old vectors are under the
   retired key and match nothing). $0 at Voyage. It starts by itself at the next
   `ReconcileEmbeddings` run (every 3 hours, and at boot); `kick/0` there starts
   it now, but ONLY once `sparse_written?/0` is true on every task (each polls
   the flag every 60 s). A task with the old flag still skips writes, and it
   caches "already marked" for 30 s (`:sparse_gap_marked`), so a note it stamps
   right after the kick can be left with nothing asking for its refresh. Step 3
   finds such a note. Pace: about 7,800 notes in 15 minutes with the disk gate open
   (2026-10-30).
3. Only when `Engram.DataMigrations.IndexVersions.run_pass()` answers `:done`
   (read only; `:more` = notes left), move `keyword_read`. Still `:more` with no
   `RefreshKeywordVectors` job left: `ReconcileEmbeddings.version_check()` runs
   it again.

Rolling back to a release without this feature resumes the writes but does not
start the refresh; it runs once a release with the feature is back.

## Step 2: drop the stored vectors

**There is no undo.** Getting them back means rewriting every note's keyword
vector from Postgres. The other way back is restoring a Qdrant backup, which
loses every write since.

### Before

Stop at the first one that does not hold.

1. **kwsearch serves.** `keyword_read` is `tantivy` and has served without
   fallbacks for as long as you want a way back:
   `sum by (outcome, reason) (increase(engram_prom_ex_search_keyword_fallback_total{env="prod"}[24h]))`
   is empty or 0.
2. **kwsearch is complete.** After the drop a chunk missing there is found by
   no keyword search until it is repaired. All three must hold, whatever the
   date:
   - Two finished walks in a row repaired 0 live notes and skipped 0 notes.
     Repairs with `note="gone"` (trashed or missing notes) do not count: no
     search shows those leftovers.
   - The second of them is a daily one (about 01:50 UTC, every user compared
     with Postgres), not only the hourly repair of Engram#3157.
   - The 24 hours before the drop had no failed kwsearch read (the query in 1).

   Per walk: `keyword_reconcile_runs_total{outcome="done"}` went up while
   `keyword_reconcile_repaired_total{note="live"}` and
   `keyword_reconcile_skipped_total` did not (all
   `engram_prom_ex_search_...{env="prod"}`). An older release has no `note`
   label and counts both kinds together. A live repair starts the count again. On 2026-12-22 every daily walk still repaired the same 192 notes;
   Engram#3157 is the fix and must be running first.
3. **The writes are stopped.** `keyword_sparse_write` has been `false` for at
   least 10 minutes, so no job still holds a keyword vector. (A late write is
   refused with a 400 and retried, which can re-embed that note.) The drop asks
   every node itself and refuses if one still uses the vectors.
4. **The rollback floor is raised.** After the drop, the first release that is
   safe to roll back to is the first one containing this feature: the first
   whose changelog lists "keyword write stop". **Any release without the keyword
   write stop is unsafe after the drop**, however new: it refuses the collection
   at boot (`incompatible_collection_schema`), stops indexing, and still writes
   the dropped vector. So, once that release's tag exists and prod runs it,
   merge a PR that sets `priv/release_floor` to that tag and adds this feature's
   merge commit to `priv/release_floor_contains` (`rollback-floor.md`; Todd's
   decision). Check: `git show origin/main:priv/release_floor`. The floor blocks
   image PRs and release tags only. The `allow-below-floor` label, an
   `[allow-below-floor]` tag and an ECS service pointed by hand at an old task
   definition all pass it. To go below it anyway, first create the vector again
   ("Undo after the drop", step 1).
5. **A backup exists from after step 3.** The schedule takes one daily at 15:00
   UTC; the Backups tab of the Qdrant Cloud console shows it, and takes one by
   hand. Wait until it says complete. Restoring means a NEW cluster and a PR
   that re-wires `QDRANT_URL` (engram-infra `qdrant-prod-cluster.md`).
6. **Qdrant is idle.** No rebuild or keyword refresh is running, and the
   collection reads `green` with optimizer `ok` (engram-infra
   `qdrant-capacity-runbook.md`, "Read the live numbers by hand"). The drop
   checks the last two itself. Note `points_count` and the used bytes for
   "After".

### Do it

On prod, from any one task (on staging the collection is `obsidian_notes`, and
the shell is `docker exec engram-saas bin/engram rpc '...'`):

```bash
rpc() { aws ecs execute-command --cluster engram-prod --task <task-id> \
  --container engram --interactive --command "/app/bin/engram rpc '$1'"; }

# Read only. Expect {:tantivy, false}.
rpc 'IO.inspect({Engram.KeywordStore.read(), Engram.KeywordStore.sparse_written?()})'
# THE DROP, no undo. The argument is the collection's name, typed out.
rpc 'IO.inspect(Engram.KeywordStore.drop_sparse_vectors("engram_notes"))'
```

`:ok` = done (also when it was already gone). It refuses with:

| Answer | Meaning |
|---|---|
| `:sparse_store_in_use` | This node still writes or reads the vectors. Fix the flags. |
| `{:peer_behind, node}` | That node still does, or runs a release without this feature. Wait for its flag poll (60 s) or the rollout. |
| `{:peer_unreachable, node}`, `{:members_missing, nil}` | A node did not answer or has not joined the cluster, so nobody can say. |
| `{:not_settled, status, optimizer}` | Not `green` and `ok`: Qdrant is optimizing or broken. Wait, or fix it first. |
| `{:confirm_with, name}` | Wrong collection name. |
| `{:qdrant_version, v}` | Below 1.19.0 a restart after the drop could lose points (qdrant#9105). |
| `:prevent_unoptimized` | On 1.19.2 the delete can hang the server for good with that setting on (qdrant#12140, fixed in 1.20.4). We never set it. |
| `:collection_unreadable` | Qdrant did not answer. |

Any other error (a timeout, a 5xx) does not mean it failed: it is sent once, and
Qdrant may still be working on it. Read the collection, then run it again (it is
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
undone. The delete itself leaves nothing running. The optimizer may then merge
some segments, because it sizes a segment by its largest vector and that may
have been the keyword one: ordinary work, one merge at a time.

### After

- Disk: `GET /collections/engram_notes/memory`, `sparse_vectors` is empty, and
  `kubelet_volume_stats_used_bytes` fell.
- Points count unchanged; a hybrid and a keyword search answer; one edited note
  gets indexed.
- With the vector gone, the app ignores both flags in the other direction
  (`Qdrant.keyword_vector?/1`, read in the background once a minute per node
  while a flag needs it; a failed read keeps the last answer): reads stay on
  kwsearch and writes stay stopped, so merging an old revert PR cannot take
  search or indexing down. A node that last looked before the drop can get a
  few 400s until its first read returns. `KEYWORD_FEED=off` is NOT covered:
  the app then refuses the collection. Keep the feed on.

## Undo after the drop

Not the same as undoing the stop: notes indexed BEFORE the stop lose their vector
in the drop but keep a positive stamp, so nothing refreshes them by itself.

1. Check that the `keyword_read` flag says `tantivy`: with it on `sparse`,
   searches read the empty vector as soon as it exists. Then create it again:
   `PUT /collections/engram_notes/vectors/keyword?wait=true` with
   `{"sparse": {"modifier": "idf"}}`. The next boot moves its index on disk.
2. Set `keyword_sparse_write: true` and wait until `sparse_written?/0` is true
   on every task (about 2 minutes).
3. Clear `keyword_version` on every live note, per tenant, in batches (a prod
   data step, own yes). **No function does this yet**: it has to be written and
   tested on staging first. Then `ReconcileEmbeddings.version_check()`. The paced
   sweep refreshes each note (`RefreshKeywordVectors`). $0 at Voyage.
4. Only when `IndexVersions.run_pass()` answers `:done`, move `keyword_read` to
   `sparse`.

Cost: no money. Time: estimated 12 to 24 hours for about 370,000 notes. Basis:
the 2026-10-30 sweep did about 7,800 notes in 15 minutes with the disk gate
shutting on and off. Not measured end to end. Disk: the ~6.1 GB comes back, plus
dead copies; the sweep pauses itself at `rebuild_max_disk_percent`, so check the
arithmetic in `index-version-self-heal.md` first.

## Traps

- Flipping `keyword_read` to `sparse` after a stop but BEFORE a drop is accepted,
  and searches then miss the keywords of every note written since the stop, and
  all keywords of a user whose DEK was rotated since ("Undo before the drop").
- A `PUT /points/vectors` naming a vector the collection lacks answers 400 but is
  still in Qdrant's write-ahead log, and applies on a later restart if the vector
  exists by then (qdrant#12268, open). Harmless here: same content, same keys.
- `QdrantLayout.diff/2` leaves `sparse_vectors` out of its PATCH once the vector
  is gone. Qdrant refuses a PATCH naming an unknown vector, dense settings in the
  same request included.
