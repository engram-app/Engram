# Context Doc: Safer delete — op ids, restore, trash retention

_Last verified: 2026-12-28 (Trash page); 2026-10-25 (safer delete phase 1, epic #609, after review round 1)_

## Status
Phase 1 shipped behind MCP. REST, the web app and the plugin still delete
without an op id; those rows are restored one at a time from the web Trash page.

## The Trash page (web)

- `GET /api/trash` (`Engram.Trash.Items.list/3`) pages the vault's restorable
  tombstones, newest first, each with `expires_at`. Rename tombstones, purged
  notes and attachments without a stored file are left out.
- `POST /api/trash/:kind/:id/restore` is `Folders.restore_item/4`: the same plan,
  limit check and write as `restore_op/3`, picked by id instead of op id.
- **An attachment deleted without an op id lasts 24 hours, not the plan's window**:
  the blob GC takes its file (`Trash.plain_attachment_cutoff/1`, one constant for
  the GC, the restore and the list). A note deleted the same way keeps the full
  window.
- Each page reads one range of `notes_trashed_vault_page` and
  `attachments_trashed_vault_page` (`(vault_id, deleted_at, id)`), whatever other
  vaults or users have in their trash. Their predicates are `only_trashed/1`'s:
  change one, change the other (`test/engram/trash/items_plan_test.exs`).
- A user key that will not load is a retryable 503 `dek_unavailable` for the list
  and the restore (`Crypto.key_ready/1`), never a page of unreadable rows. MCP
  `restore_deleted` asks the same first and answers "try again", nothing restored.
  Both restores ask again before every chunk of notes and of files, so a key lost
  partway is that same answer, not `unreadable` rows: the chunks before it stay
  restored, and the same op id brings back the rest.
- A row whose name cannot be decrypted is listed as unreadable with no Restore
  button. Restore answers `unreadable` for it; its text may still be readable.

## Delete forever and Empty trash (web only)

`DELETE /api/trash/:kind/:id` and `POST /api/trash/empty` (#3347), behind
`RequireSession`: an API key, plugin token or AI connection can delete and
restore, but never erase. Both live in `Engram.Trash.Erase`, which owns no erase
of its own: notes go through `HardDelete`, files through
`AttachmentBlobGC.erase_page/4` (the reaper's claim, delete, finalize, in the
owner's tenant).

- **A restore wins.** Both paths re-check `deleted_at` under the row's lock (a
  file: the vault lock too), so an item restored a moment before survives
  (`test/engram/trash/erase_race_test.exs`). One item goes only by the deletion
  the user saw: restored and deleted again in between, it answers `not_erased`.
- **Empty is a job** (`Engram.Workers.EmptyTrash`, args: ids and `before`).
  `before` is the press, in whole seconds, since a file's `deleted_at` has no
  more: something deleted in that very second stays. Batches for 30 s, then
  snoozes.
- **Refused is said.** Index or storage down: the item is still listed; one item
  answers 503 `not_erased`, the job fails and retries. `GET /api/trash` says
  `emptying` until then, and the page polls it.
- **A killed run's files are finished later.** They stay claimed for
  `AttachmentBlobGC.stale_claim_seconds/0` and the list hides claimed files, so
  the job's retries wait longer than that in all (`EmptyTrash.backoff/1`). If it
  still gives up, `GET /api/trash` says `empty_failed`, and the page does not
  say "emptied" over an empty list.
- **A new table that names a note** goes on `HardDelete`'s strip list: the notes
  row stays, so its `ON DELETE CASCADE` never fires. A test in `erase_test.exs`
  reads the Postgres catalog and fails for one that is on neither list.
- **Not behind `trash_purge`**: that switch is for the timed purge.
- **What stays**: the tombstone row (encrypted path, title, tags; dates), as
  after the nightly purge. Backups hold the content for up to 90 days, which the
  confirm says.

## What This Is

Every MCP delete (`delete_note`, `delete_folder`, `delete_attachment`) is a soft
delete stamped with one **op id**. The tool returns `delete_op_id` and
`restorable_until`; `restore_deleted(op_id)` brings back everything that call
removed. Background: on 2026-10-24 an agent's `delete_folder` removed 7,440
attachments and only S3 versioning saved the blobs (#2159).

## How it works

- **Stamp.** `notes.delete_op_id` / `attachments.delete_op_id` (nullable uuid,
  partial index `WHERE delete_op_id IS NOT NULL`). The existing delete paths take
  `op_id:` (`Notes.delete_note/4`, `Notes.delete_scanned/4`,
  `Attachments.delete_attachment/4`, `batch_delete/4`, `delete_scanned_paths/4`,
  `Folders.delete/4`, `Folders.batch_delete/4`). There is no second delete path.
- **Only tombstones carry a stamp.** Every undelete clears it: `move_note`'s
  resurrect, the folder-marker revive in `upsert_folder_marker(s)`, and
  `Attachments.revive_tombstones/3`. Only live rows can be deleted, so a
  tombstone's stamp is always its own delete's. A retried folder delete stamps
  only what IT removed; earlier rows keep the earlier op.
- **Rename/move tombstones are never stamped**, so an op can never resurrect a
  rename's old path.
- **One restore entry point: `Folders.restore_op/3`.** It plans both tables
  first (read-only), refuses with `{:error, {:limit_reached, key, limit,
  current}}` before writing anything if the result would pass `notes_cap` or
  `attachment_bytes_cap`, then restores markers (through the create path, which
  revives in place), notes, attachments. Skips, with a reason: `:path_taken`
  (a live row holds the path), `:expired` (past retention), `:unavailable` (blob
  claimed or reaped by the GC), `:note_path` (an attachment stored at a `.md` or
  `.canvas` path: reviving it would overwrite the note on devices), `:changed` (row moved since the plan).
- **Notes** come back through `move_note/7`, the same resurrect leg an id-keyed
  re-push uses, minus the delete-wins window (`recent_same_path_tombstone?`).
  Paths are claimed in the index authority BEFORE the row transactions
  (`crdt-create-is-a-rename.md`), then chunks of 100 per transaction, each row
  in its own savepoint, each chunk broadcast after it commits. This only holds
  because `restore_deleted` is in the MCP controller's `@no_request_txn`: inside
  the request transaction every chunk collapses into one (vault lock held for
  the whole undo, claims inside a transaction, broadcasts before commit). Each note
  gets a fresh seq, an upsert broadcast and `ContentCommit.enqueue_jobs` (the
  delete dropped its Qdrant points, so **a restore re-embeds: real Voyage spend**
  for a large undo).
- **Attachments** come back only through `Attachments.revive_tombstones/3`.

## Retention

`trash_retention_days` in `LimitKeys`: 7 Free, 28 Starter/Pro. The 28 lives in
`Engram.Trash.days/0`, which vaults and the note purge use too.
**Deletions from before the window was shortened keep 30 days:** the moment is
the `trash_window_28_days` row of `maintenance_cursors`, written by the
migration as 7 days after it ran (so a late release or a short rollback never
cuts a promised 30). Over the two days after it the window tapers from 30 to
28. Never compute `now - days` yourself: `Trash.cutoff/3` (sets) and
`Trash.expires_at/3` (one row) are the same rule, so restore, purge and the
date shown cannot disagree.

**After a rollback longer than a week, move the row before releasing again**,
while the old release is still live. Skipping it costs users 2 of the 30 days
they were told:

```sql
UPDATE maintenance_cursors SET updated_at = now(), cursor = jsonb_build_object('at',
  to_char((now() + interval '7 days') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
WHERE name = 'trash_window_28_days';
```

Read `trash_retention_days` ONLY through `Billing.trash_retention_days/1`. Every "no cap"
spelling (nil, -1, self-host `:unlimited`) takes the Pro window: for retention,
"unlimited" cannot mean "keep forever" or the GC never reaps. Floors at 1 day.
`AttachmentBlobGC` cuts off per vault owner with that same function, and
`restore_op` filters expired rows with it, so the two windows cannot disagree.
Trashed notes are erased by `Engram.Workers.TrashPurgeOwner` (flag
`trash_purge`), one job per owner: past the longer of the standard window and
the owner's, a note's content, children, index points and version blobs go and
its row stays as a tombstone. The delete's own index job
(`DeleteNoteIndex`) schedules it for the expiry, so the delete pays no query for
it; it erases all that is due (100 notes a transaction, 30 s, then back of the
`cleanup` queue) and schedules itself for the owner's next expiry. The window is
read when it runs, not when it is scheduled. `Engram.Workers.TrashPurge` (daily,
10:22 UTC, and at boot) gives any owner whose trash expires within 26 h a job at
that expiry, so a lost job is replaced before it is late.
`trashed_vectors_keep_hours` (default off) keeps a trashed note's vectors for a
free restore; the purge and "delete forever" ignore it (`trashed-vectors-wait.md`).
`trash_purge: false` stops both; the next sweep after it is back on restarts
them. It replaced one fleet-wide job that erased 100 notes and then slept for 5
minutes: about 3 s of work per run.

The transaction that deletes a note's rows also queues
`Engram.Workers.DeleteBlobs` with its version blobs' keys, 10 minutes out. The
purge then deletes the blobs and drops the job, so the job runs only when the
purge was killed or storage failed (20 attempts over days). A discard alerts:
its args are the last record of the keys, and the Pruner deletes it 24 h later.

**Only stamped tombstones get the retention.** A tombstone with no
`delete_op_id` (plugin and REST deletes) keeps the old 24 h GC grace. The web
Trash page can restore it for that day and refuses it after, by the same cutoff. `eligible/2` in the GC: `deleted_at < grace AND (delete_op_id IS NULL
OR deleted_at < retention)`.

**Accepted risk: the window follows the CURRENT plan.** Retention is read at
sweep and restore time, not stamped at delete time. A Pro user who deletes
(told 28 days) then downgrades to Free loses the blobs at day 7; the reverse
(Free delete, then upgrade) can bring notes back with their attachments
`:unavailable` if the GC already reaped them. The tool description and the
`restorable_until` schema say "on your current plan". Pinning needs a column
(`restorable_until` per row); not worth it for phase 1. Self-host has no knob:
`cap/2` is nil with enforcement off, so it is always the Pro window.

## Traps

1. **The GC race (#2195).** A row revived after the GC claimed its key but before
   the S3 delete came back live with no bytes. `revive_tombstones/3` takes the
   vault lock FIRST (`next_seq_block!`, the lock the GC claim takes) and revives
   only rows with a `storage_key`, NO claim at all, and no live row at the
   path. A STALE claim is refused too: it only says the run died, not whether
   before or after its S3 delete. The GC settles every stale claim: a row
   still past its window is re-claimed and finalized; a row no longer due
   (retention went UP after the claim, e.g. Free to Pro) has its blob checked
   with `Storage.presence/1`, then, under the vault lock and guarded by the
   observed claim stamp, the claim is dropped (`:present`: restorable again)
   or the row finalized (`:missing`). A storage error (`{:error, _}`) is
   unknown: the row keeps its claim and key, and the next run asks again.
   `presence/1` is the only presence check (there is no boolean `exists?`);
   every caller must handle `{:error, _}` as unknown. Accepted low: the
   settle query takes 1,000 stale claims unordered and drops due ones
   afterwards, so past 1,000 a not-due row can wait one run (self-heals).
   Never write `deleted_at: nil` on an attachment anywhere else.
2. **Every claimed-but-not-restored path is released.** The restore claims
   all paths up front; a row that then does not come back (`path_taken`,
   `changed`, `unreadable`, or every row from a chunk that raised or had no key) would leave
   a durable claim naming a tombstone, a path nothing can be renamed into.
   After each chunk (and for the rest when the restore stops, also while still
   claiming one by one) `ReleaseIndexEntries` is
   enqueued for them; it re-checks the note is still gone. A damaged note
   (path or content will not decrypt) is a skip as `unreadable`, never a
   raise, so it cannot stop every retry at the same row.
2b. **A path taken mid-restore.** Each row's `move_note` write runs with
   `mode: :savepoint`, so a unique violation is a `:path_taken` skip, not an
   aborted chunk (25P02 on the next statement). A path the index MAP holds for
   another note (a stale entry the row check cannot see) makes the batch claim
   refuse; the restore then claims one by one and skips the held ones. Anything
   still raising becomes a tool error saying `restore_deleted` is safe to call
   again: committed chunks left the op, so a retry restores only the rest.
3. **The delete's `ReleaseIndexEntries` job can run after a fast restore's
   claim** and drop it. The restored note is then unclaimed, which projection
   treats as benign (it never acts on absence).
4. **`restore_op` re-uses `create_folder_markers`**, which may revive a newer
   marker tombstone than the op's own; the op's marker then stays a tombstone
   with its stamp. Harmless (a live marker exists), but a repeat restore lists
   it again as a no-op create.
5. **Restore is not exempt from `notes_cap`**, unlike a sync resurrect
   (`genesis_resurrect`): an undo can bring back thousands of notes at once.
6. **Note tombstones keep their stamp forever** (no note sweep), so
   `notes_delete_op_id_index` grows with every MCP-deleted note. Small for now;
   a phase-2 sweep should clear `delete_op_id` past retention.

## Tests

- `test/engram/trash/erase_test.exs`, `erase_race_test.exs`: delete forever and
  empty trash; a restore that commits meanwhile, on real connections.
- `test/engram/attachments/revive_tombstones_test.exs` — the race itself (revive
  from inside the GC's S3 delete stub), stale claims refused.
- `test/engram/attachments/revive_tombstones_lock_test.exs` — the revive waits
  on an open GC claim's vault lock (two real connections).
- `test/engram_web/controllers/mcp_restore_deleted_txn_test.exs` — through the
  controller: chunk 1 is visible to another connection while chunk 2 runs, a
  failure keeps it, and the error says retry is safe.
- `test/engram/delete_op_id_test.exs` — stamping, retried delete, rename tombstones.
- `test/engram/folders_restore_op_test.exs` — 1,000+ item chunked restore, path
  taken, caps, expiry, cross-tenant RLS with a CONTROL test.
- `test/engram/workers/attachment_blob_gc_test.exs` — retention per user and self-host.
- `test/engram/mcp/handlers_restore_deleted_test.exs` — the MCP contract.
