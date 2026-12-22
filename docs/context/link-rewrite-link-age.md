# Which links a rename rewrite may change (link age)

A rename job can run long after its rename (database pressure, the kill switch).
By then another note may hold the old name, and a link typed for it must not be
rewritten (issue 3155).

## Rule

- `note_links.inserted_at` is the time of the note write that **first carried**
  the link, not the time the row was inserted. Re-inserts hand it on, and so does
  a rewrite's new spelling (`Engram.Links.LinkAge`).
- A rename job changes the links older than its `renamed_at`.
- It changes newer links too **while the old name is free**: a note typed offline
  that reaches the server late is still repaired (up to 10 minutes).
- Once another row holds the old name, or held it since the rename, newer links
  stay as typed. "Name" is the basename, so a same-named file in another folder
  counts.
- A spelling with more copies in the note than eligible rows is left whole.

## "Taken since the rename": what is seen

- Held now: a live row with the basename.
- Taken and freed: a tombstone deleted at or after `renamed_at` (delete, or a
  REST/MCP rename), or a rewrite job for that basename (a web rename that moved
  the row in place).
- **Not seen**, so newer links are rewritten as before: the new row was renamed
  in place by the Obsidian plugin, restored under another name, or purged from
  the trash, all before the job ran.

A link typed before the new note exists (`[[Inbox]]`, then create `Inbox`) is
rewritten while the name is free, as before this rule.

## Left unchanged on purpose (the safe side)

Only once the name is taken:

- A restored or imported note: its links are as new as the restore or import.
- A note saved again after the rename, before its first indexing.
- A note whose links were indexed again while a rewrite of it was in flight.

Whatever the name:

- A link past the 20,000 stored per note that repeats a spelling.

A job queued before this shipped judges a row re-inserted between its rename and
the deploy as newer. Rows from before the deploy are older than any later rename,
so no backfill is needed.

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
