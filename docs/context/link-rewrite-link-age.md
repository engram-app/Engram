# Which links a rename rewrite may change (link age)

A rename job can run long after its rename (database pressure, the kill switch).
By then another note may hold the old name, and a link typed for it must not be
rewritten (issue 3155).

## Rule

- `note_links.inserted_at` is the time of the note write that **first carried**
  the link, not the time the row was inserted. Re-inserts hand it on, and so does
  a rewrite's new spelling (`Engram.Links.LinkAge`).
- A rename job changes only links older than its `renamed_at`.
- A spelling with more copies in the note than older rows is left whole.

There is no "is the name reused" check. A link to a new `Inbox` that is renamed to
`Later` follows the second job; if the new `Inbox` is deleted it stays `[[Inbox]]`.

## Left unchanged on purpose (the safe side)

The link stays as typed, possibly dangling. It is never pointed somewhere else.

- A restored or imported note: its links are as new as the restore or import.
- A note saved again after the rename, before its first indexing.
- A note whose links were indexed again while a rewrite of it was in flight.
- A link past the 20,000 stored per note that repeats a spelling.
- A job queued before this shipped, for a row re-inserted between its rename and
  the deploy. Rows from before the deploy are older than any later rename, so no
  backfill is needed.

## Known limit

Two different notes that held one name in turn, with both rename jobs still
waiting and the **second run first**: the second job also takes the links that
meant the first note. The queue runs one job at a time in insert order, so this
needs the first job to be held while the second is not.
