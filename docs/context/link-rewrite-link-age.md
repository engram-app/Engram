# Which links a rename rewrite may change (link age)

A rename job can run long after its rename (database pressure, the kill switch).
By then another note may hold the old name, and a link typed for it must not be
rewritten (issue 3155).

## Rule

- `note_links.inserted_at` is the time of the note write that **first carried**
  the link, not the time the row was inserted. Re-inserts hand it on, and so does
  a rewrite's new spelling (`Engram.Links.LinkAge`), unless another row left the
  new name (see "A note that takes a path another note left").
- A rename job changes the links older than its `renamed_at`.
- It changes newer links too **while the old name is free**: a note typed offline
  that reaches the server late is still repaired (up to 10 minutes).
- Once another row holds the old name, or held it since the rename, newer links
  stay as typed. "Name" is the basename, so a same-named file in another folder
  counts.
- A spelling with more copies in the note than eligible rows is left whole.

## Canvases

- All links of a board are planned together, so copies are counted over the
  whole board, as over a whole note.
- A file card counts as a link spelled as its full path. It is changed only when
  that path is exactly the old one.
- So for a file card the old name is "taken" only by a row at that path (letter
  case aside), not by a same-named file in another folder. Taken and freed since
  the rename still goes by basename.
- A file card of a board last extracted before file cards were stored has no
  row, so a rename does not find it until the board's next edit, or until the
  `NoteMeta` v3 pass reaches it (`note_meta_backfill`, off by default; see
  `data-migrations-ledger.md`).

## Properties

- A property is a link when the link is its whole text (`[[Note]]` or
  `[label](Note.md)`), alone, in a list or nested, as in Obsidian 1.12.7. An
  embed or a link with words around it is not (`Engram.Links.PropertyLinks`).
- Property links have negative positions in `note_links` (`-count..-1`), so
  `position < 0` tells a stored property link from a body link. Copies and ages
  are kept apart for the two: a property link never counts for a body link.
- A note last extracted before properties counted has no row for them:
  - Only a property names the file: a rename does not find the note until its
    next edit, or until the `NoteMeta` v4 pass reaches it
    (`note_meta_backfill`, off by default; see `data-migrations-ledger.md`).
  - The body names it too: the body link is changed as before. The property
    follows with the rename's sweep about a minute later, but only while no
    other file has the old basename. Otherwise it stays as typed.
- A property is one value in the CRDT map. Edited at the same moment, the
  person's version wins whole, and their edit's extraction queues the repair.
- Not rewritten: a property kept as its raw source because its YAML could not be
  read, and any property of a block kept as body text.
- A read of a note whose linking properties need yamerl, or are past 32 KB,
  takes the property links from the stored rows and the body links from the
  text, as yamerl takes milliseconds where the native reader takes microseconds.
- Stored rows during a rolling deploy: the older release never writes a negative
  position. If it re-reads a note it drops the property rows, and the note's next
  edit stores them again.
- A name with a line break in it is not a link in a property.

## "Taken since the rename": what is seen

- Held now: a live row with the basename.
- Taken and freed: a note or attachment deleted at or after `renamed_at`, or a
  rewrite job for that basename (a REST/MCP or web rename of the other row).
- **Not seen**, so newer links are rewritten as before: the new row was renamed
  in place by the Obsidian plugin, restored under another name, or purged from
  the trash, or was a note deleted before any content reached the server, all
  before the job ran.

A link typed before the new note exists (`[[Inbox]]`, then create `Inbox`) is
rewritten while the name is free, as before this rule.

Deleting an old `[[Inbox]]` and typing it again in the same note, meant for the
new note, keeps the old link's time and is rewritten.

## What the check costs

Asked only when a newer link would really change, once per page of 100 linking
notes for all of the page's targets. Three reads, none growing with the vault:

- Notes and attachments: the vault's rows changed after the rename's `seq`,
  at most 1,000 of each, on `(vault_id, seq, id)`. The rename's own rows are at
  or below that `seq`. No other account's rows are read, and no vault-sized
  read: an index by deletion time (`notes_trashed_deleted_at`, since dropped)
  served every account and was picked for a large user. The read runs
  with sorts off (`Repo.index_order_only/2`): without that the planner read a
  whole 1,500-row vault and sorted it.
- Jobs: this vault's rewrite jobs (`args @> {"rewrite_vault": ...}` on
  `oban_jobs_args_index`), so bounded by job retention, not by other accounts.

Over 1,000 changed rows since the rename (any write counts, the rewrites of a
large rename included), every name counts as taken: a late offline link keeps
the old name. It is never pointed at another file. A job runs within seconds to
10 minutes of its rename, so an ordinary vault stays below that.

Jobs queued before this shipped have no `rewrite_vault` key, so neither lookup
sees them, and no `seq`, so every name counts as taken; gone
once they have run.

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
the vault's rewrite jobs.

## A note that takes a path another note left (issue 3456)

A moves `p/x` to `r/x`, then B moves `q/x` to `p/x`. Once B's job has run, B's
links read `[[p/x]]`, exactly as A's did. A's job, its sweep a minute later, a
retry or a repair would take them for A's. Two rules in `settle_left_names/4`:

- **Age.** A link rewritten onto a name that another row has or left gets at
  least the time its page began, and that row's `renamed_at`. So A's rename
  counts it as newer, and B's later renames still count it as older. The name is
  the basename, read from every rewrite job still stored, finished ones too (a
  repair repeats those). A new name no other row has or left keeps its time.
- **Together.** While A's rename from that very path still waits, B's job changes
  A's links in the same write, in the notes it writes anyway. Two copies of one
  spelling could not be told apart afterwards. A's new path may be one that C
  left, so this repeats, up to 5 steps and 20 jobs a step.

Job args did not change, so jobs from an older release run, and an older node can
run new ones.

Past the step or job limit, or when A's waiting rename differs from B's new path
only by letter case, a note that links both keeps A's link as typed.

## A note renamed after its folder moved (issue 3469)

A folder move leaves no tombstones: its job holds the folder's old path (sealed)
and only the hash of each note's. The job builds a note's old path from the old
folder plus where the note was under it, and checks it against the hash
(`moved_paths/4`). That end is taken from:

- the path the note has now, then
- the paths its later renames left, newest first, when the first does not match
  (the note was renamed since). One more `oban_jobs` read for the page, and only
  then. Past 2,000 stored renames of the page's lost notes, they stay lost.

A note given another name by the Obsidian plugin leaves no job, so the old path
stays unknown and the links to it stay as typed.

### A link that arrives after the move's jobs are done (issue 3471)

`ExtractNoteLinks` repeats a rename of the last 10 minutes for a link that
dangles, counted from the rename's own `renamed_at`: a repair is a newer row for
the same rename and does not extend it.

- **A single rename**: one repair per renamed file, walking every note that links
  the name, as its own job did.
- **A folder's rename**: one repair for the late note, however many links it has
  (`RewriteNoteLinks.folder_repairs/5`; one more per 1,000 files). It is a folder
  chain with the files the note links as `targets`, and `source_note_id`, so it
  reads that note only and not the others that link those names.

A repair can end with nothing changed: a link newer than the rename stays while
another file has the name, as with many notes named `README`. The link still
dangles, so each edit asks again. For a folder's rename `repair_key` stops that:
a hash of the rename, the files, and the note's links to them with their times.
The same key is queued once in 10 minutes, a finished job included. A link typed
again has a new time, so it gets a new repair. A repair that failed is cancelled
rather than completed, so the next edit repeats it. A single rename has no such
key: each edit may queue one job per renamed file until the 10 minutes are over.

A per-file repair of a folder's rename without `folder_move` (an older release
queued it) is discarded as `old_path_unrecoverable`, as before.

For each basename it repeats the newest rename away from each path the note's
links name, and the newest of the others for a bare link. The newest alone would
miss `[[a/x]]` when `x` was renamed again after folder `a` moved.

## Which row a name meant (`Engram.Links.NameHistory`)

`[[x]]` names one of all rows called `x`, by where they were when it was written.
Judged by the paths of today, it moves to whichever row a later rename left in
the right place. So when two or more rows were renamed from or to the name:

- The vault just before the first stored rename after the link's time is the
  vault the link was written in, for that name. The link is resolved there, and
  only the row it names may change it.
- That counts only if the row was itself renamed then or later. A row with no
  stored rename may have come to its path unseen (a move by the Obsidian plugin
  leaves no job), so the paths of today decide, as they do for any other name.
- The paths of today decide too when an old path cannot be read, and past 2,000
  stored renames of those rows.
- Copies of one spelling in a note that meant different rows are taken only by
  the row the oldest meant, and only if the paths of today agree.

## Two jobs at once

The queue limit is per node, so two jobs of one vault can overlap. A note's link
times are read again right before that note is written. This narrows the window
from a page of 100 notes to one note; it does not close it, as a job's text write
and its `note_links` write are separate.

## What the two rules cost

- Per page: two `oban_jobs` reads over the vault's stored rewrite jobs, so linear
  in its renames over the job retention (24 h). One takes about 0.1 s at 20,000
  finished jobs in one vault.
- When two or more rows were renamed from or to the name: one more such read,
  the old paths (tombstones), and one read of creation times per kind.
- Per linking note: one `note_links` read by source note.

## Not covered

- A note holding one spelling for two notes: which copy meant which is unknown.
  The copies are left as typed or follow the later note.
- A link whose own note has no stored rename (older than 24 h, or moved by the
  Obsidian plugin), while a note of the same name was renamed: the paths of today
  decide, so a bare link can go to the wrong note.
- A link typed for a note created after it, once that name was renamed about.
- A note moved to the vault root, whose full path then reads like a bare link.
- A note that leaves its path and comes back while another note uses that path in
  between and moves on (four renames inside one queue delay). The first job finds
  nothing to change and ends, so it no longer bounds the other note's job. The
  rule above settles it (tested), but not when it falls back to the paths of
  today: then the link goes to the other note.
- Two jobs that write the same note at the same moment (see above).
