# Context Doc: keeping a trashed note's vectors for a while

_Last verified: 2027-01-01 (code and unit tests only; not run on staging or prod)_

## What this is

A delete drops a note's search vectors at once, so a restore embeds every chunk
again: it costs Voyage tokens and is charged to the user's embedding allowance.
`trashed_vectors_keep_hours` (whole hours, 0 to 648, **default 0 = off**) keeps
them that long. Issue #2523, items 4 and 13. The most is 27 days: the 28-day
trash purge deletes vectors note by note, far slower than `PurgeTrashedVectors`.

| What | When it goes |
|---|---|
| Its place in lists and search, its links, name terms and keyword docs | at the delete |
| Its vectors (Qdrant points) and `chunk_points` rows | after the wait, by `PurgeTrashedVectors` |

- The flag's one home is `Engram.Indexing.TrashedVectors`.
- `DeleteNoteIndex` still runs for every delete. Inside the wait it makes no
  Qdrant call.
- Delete forever, empty trash, the trash purge, and vault and account deletes
  never ask about the wait.
- The wait counts from the note's LAST delete.

## The removal

`Engram.Workers.PurgeTrashedVectors`, one pending job per owner, queue
`cleanup`. It names no note and reads what is due when it runs, so a restore, a
second delete or a changed flag needs no cancel. At most 100 notes and about
5,000 points a page (one larger note goes alone), deletes by point id (1,000 a
call), one transaction for the page's rows, 30 s a run, one run an hour per
owner: a note can go up to an hour late.

`OrphanSweep` (daily) is the backstop for a lost job or a rollback: it gives a
note more than 3 hours overdue a `DeleteNoteIndex`, which then removes
everything. It does so when its walk reaches the note, and that walk reads 1,000
trashed rows a day for all accounts, so it can take weeks.

## Why a restore is free

The chunk rows still name their points and hold the reuse fingerprints, so the
restore's index pass reuses every chunk. Only the keyword docs are gone: the
delete sets `slice_sum = 0` on the rows, the existing mark for "no keyword doc
of its own", and the pass feeds them again.

## What users see

Nothing counts a trashed note: `Indexing.point_count/2` (the account's search
point cap) and the average length keyword ranking uses read live notes only.
Search leaves up to 1,024 trashed notes (`folder_post_filter_ids`) out of the
Qdrant query by id. With more it asks Qdrant for more points and drops theirs, so a page can still come up
short when a very large folder on the same topic was just deleted.

## Turning it on

1. The release that holds this code is on every node.
2. engram-infra: add `trashed_vectors_keep_hours` (integer, 0 to 648) to
   `service_flags/schema.json`.
3. Staging: set 1. Delete a note, search for it (gone), restore it: no Voyage
   call, and it is found by words and by meaning. Delete another and wait two
   hours: its `chunk_points` rows are gone.
4. Prod: a reviewed flags PR with the value, and its revert PR ready.

Cost of waiting: each trashed chunk holds its Qdrant slot for the wait. The
point cap counts live notes only, so size the wait against free disk first.

**Turning it off or down:** set 0, or fewer hours. New deletes follow it at once.
What was waiting is not freed at once: the next daily `OrphanSweep` starts every
job that is now set too late (`PurgeTrashedVectors.pull_forward/0`). At 0
everything goes within about a day. At fewer hours, notes past the new wait go
then, and the rest when they reach it. Until a note goes, search may no longer
leave it out of the Qdrant query: they never show, but a page on the same topic can come up short.

**Rolling back the release** with jobs queued: set the flag to 0 first if you
can. The old release has no such worker, so the jobs fail and are discarded, and
its `OrphanSweep` cleans up trashed notes that still have chunk rows, a page a
day.

## Races left open

- An index pass already running across a delete AND a restore can commit without
  feeding its kept chunks' keyword docs again. The daily
  `ReconcileKeywordIndex` repairs it; the note is found by meaning meanwhile.
- A restore in the moment the removal runs (the wait is over) can lose its
  points. The note is flagged and indexed again, and that can be charged.
