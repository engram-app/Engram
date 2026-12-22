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
- A note that reaches the server after the rename, even if typed before it on an
  offline device. The bind-time repair used to rewrite these for 10 minutes; it
  now repairs only notes the server already held at rename time.
- A note saved again after the rename, before its first indexing.
- A note whose links were indexed again while a rewrite of it was in flight.
- A link past the 20,000 stored per note that repeats a spelling.
- A job queued before this shipped, for a row re-inserted between its rename and
  the deploy. Rows from before the deploy are older than any later rename, so no
  backfill is needed.

## How often it happens

`engram_prom_ex_indexing_link_rewrite_reused_name_left_total` and the Loki line
"link rewrite left links whose name another note now holds" (hashed ids), per
rewrite pass.

## Two notes that held one path in turn

Both rename jobs may still be waiting, in either order. The later rename changes
only links written after the earlier one (`earlier_renames/2`), so each link
follows its own note. One `oban_jobs` read per page of 100 linking notes, over
the vault's waiting rewrite jobs.

Still left as typed or taken by the later note: a note holding the same spelling
for both notes (which copy meant which is unknown), and two same-named notes at
*different* paths.
