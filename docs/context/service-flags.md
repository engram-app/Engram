# Service flags (flags as code)

A short allowlist of operational settings is flipped by a reviewed PR to
engram-infra, never by an rpc. The backend reads the file; it has no admin
endpoint and no write path for it.

- Backend: `lib/engram/service_config/flags.ex` (reader), precedence in
  `Engram.ServiceConfig.Overrides.fetch/1`.
- Infra: `service_flags/schema.json`, `bin/check-service-flags`,
  `main/envs/{prod,staging-fastraid}/service_flags.json` and its doc
  `docs/context/service-flags-as-code.md` (engram-infra).

## Keys

Exactly the schema's properties (`Overrides.flag_keys/0`; change both
together): `keyword_reconcile`, `client_logs_stop_writes`, `plugin_floor_enabled`,
`plugin_floor`, `paused_accounts`, `folder_path_hash_drop`,
`notes_shape_relax`, `notes_name_unique_build`, `notes_manifest_name_build`, `notes_path_contract`, `path_write_stop`, `chunks_write_stop`, `analytics_raw_retention`, `body_drift_audit`, `body_audit_leftovers`, `body_repair`, `body_repair_notes`, `canvas_shape_heal`, `index_duplicate_heal`, `reindex_c3`, `index_key_swap`, `index_window_abort`, `keyword_read`, `keyword_sparse_write`, `index_rebuild`, `rebuild_max_disk_percent`, `rebuild_report`, `account_export`, `new_access_email`, `plugin_update_email`, `welcome_email`, `keyword_vector_drop`, `keyword_vector_drop_confirm`, `dense4_add`, `dense4_write`, `dense4_fill`, `dense4_fill_points_per_s`, `dense4_read`, `dense4_oversampling`, `dense4_hnsw_ef`, `dense4_create`, `dense4_shadow` (a number from 0 to 1), `dense4_check`, `dense_vector_drop`, `dense_vector_drop_confirm`, `empty_point_skip`, `empty_point_purge`, `empty_point_purge_confirm`, `trashed_vectors_keep_hours`, and the other DataMigration kill switches
(`attachment_name_key`, `attachment_reseal` with its `_scope`, `_per_s` and `_undo`, `folder_table_backfill`, `name_terms_backfill`, `note_meta_backfill`,
`note_name_backfill`, `root_refs`; `FlagKeysTest` fails on any DataMigration kill switch left out). One map in `Overrides` (`@flags`) holds
them and marks the flags-only ones, so a flags-only key cannot miss the flag-key list. Every key is optional; absent means the
env value (app config / runtime.exs), then the caller's code default. Values are checked with the same validator
as a DB override (`Overrides.validate/2`); an invalid one keeps the key's old
value, except the `keyword_vector_drop*`, `dense_vector_drop*` and `empty_point_purge*` keys, where it cancels.

`keyword_reconcile` (boolean, default ON, DB row fallback on self-host) is the
off switch of the kwsearch repair (`Engram.Workers.ReconcileKeywordIndex`):
`false` stops it before its next job (a job runs at most about 4 minutes). It
also stops loading a new index, so leave it off only while something is wrong.

`index_rebuild` (`off`, `dry_run`, `on`; env `INDEX_REBUILD`) and
`rebuild_max_disk_percent` (1..100, default 75; 1 pauses the pass) steer the paid
index rebuild; `rebuild_report` (boolean, default OFF, flags-only) logs its state
every hour (`index-version-self-heal.md`). `keyword_vector_drop` and
`keyword_vector_drop_confirm` (both flags-only) order a deletion with NO undo
(`qdrant-keyword-vector-drop.md`). The `dense4_*` keys (all default OFF, DB row
fallback on self-host) and `dense_vector_drop*` (flags-only, NO undo) move the
search vectors to 4-bit, in the order `qdrant-4bit-vectors.md` gives. The
`empty_point_*` keys (flags-only, default OFF) stop writing, then delete, the
points that hold no vector (`qdrant-empty-points.md`: raise the rollback floor
first).

`trashed_vectors_keep_hours` (whole hours, 0 to 648, default 0 = off, DB row
fallback on self-host) keeps a trashed note's vectors that long, so a restore
inside it embeds and charges nothing (`trashed-vectors-wait.md`).

**At boot, jobs run before the flags load** (Oban starts first; the reader loads
on its own time). Code that destroys, starts or forgets something on a flag's
DEFAULT must ask `Flags.settled?/0` first, as `SparseGap.heal/0` does.

It needs a property in the engram-infra `service_flags/schema.json` before a PR
can set it.

`canvas_shape_heal` (boolean, default OFF, DB row fallback on self-host) gates the
canvas heal: the `CanvasShape` DataMigration sweep and the bind-time seed (a
board only the stored body holds) in `Engram.Notes.CanvasHeal` (docs/context/rest-canvas-empty-on-device.md). Turn it
on only by a reviewed flags PR, after a staging proof.

`attachment_reseal` (boolean, default OFF, DB row fallback on self-host) re-seals
format 1 attachments as format 2. `attachment_reseal_scope` (`admins`, the
default, operators included, or `all`) says whose files, `attachment_reseal_per_s` (1..20, default 1)
how fast, and `attachment_reseal_undo` (boolean, default OFF) holds it and puts
the files back (docs/context/attachment-reseal.md).

`index_duplicate_heal` (boolean, default OFF, DB row fallback on self-host) lets
the index projection remove a note's extra index paths, keeping the one its row
has (docs/context/crdt-index-room.md, #3216). Off stops it before the next run;
it does not put removed entries back. Turn it on only by a reviewed flags PR,
after a staging proof.

`drifted_body_copy` (boolean, default ON, DB row fallback on self-host) is the
kill switch of the history copy a save makes before it replaces text only the
stored body holds (`Engram.Notes.DriftedBody`). A failed copy refuses the save:
watch `engram_prom_ex_notes_drifted_body_total{result="failed"}`.

`body_write_stop` (boolean, default OFF, DB row fallback on self-host) makes a
save store a short stamp instead of the note's text when the CRDT state being
stored gives exactly that text back (`Engram.Notes.BodyWrite`,
`Engram.Notes.BodyStamp`). Inert unless `body_from_state` is on.

- Before turning it on: the rollback floor is at the first release that holds
  `BodyStamp` (an older one answers an error for such a note and its key
  rotation stops), and the body audit's gates are 0.
- Watch `engram_prom_ex_notes_body_write_*` (`stored`, `reason`, `kind`).
- Off: the next save of each note stores its text again. Rows saved meanwhile
  keep their stamp and still read from the state.
- The engram-infra `service_flags/schema.json` needs the property first. That
  PR waits for the floor raise, so prod and staging cannot set the switch before it.

`folder_copy_write_stop` (boolean, default OFF, DB row fallback on self-host)
makes a note write leave out its own encrypted copy of the folder's path
(`folder_ciphertext`, `folder_nonce`): the folder is the `folders` row the note
points at (`Engram.Notes.FolderCopy`, #3052).

- Before turning it on: the release that holds `FolderCopy` runs on every node
  (its migration lets the two columns be NULL), and the rollback floor contains
  the folder reader move (#3073, in `priv/release_floor_contains`). Releases at
  that floor read a note without a copy and write one at its next save, so the
  floor does not have to rise first.
- Old copies are not emptied: one goes when its note is next moved, deleted or
  restored. An edit in place keeps it.
- Off: the next save of each note stores a copy again. Notes saved meanwhile read
  right whatever the switch says.
- The column drop (#3054) needs this on, and a floor at a release that no longer
  names the columns.
- What is given up: the bookkeeping canary compares the copy with the folder row.
  For a note without one it only reports a deleted folder row, not a live but
  wrong one. And the heal that places a note with no folder reference reads the
  copy: `notes_live_folder_ref_check` keeps such a live note from being written, so
  never drop that check while this is on.
- The engram-infra `service_flags/schema.json` needs the property first.

`body_stamp_backfill` (`off`, `dry_run` or `on`, default `off`, DB row fallback
on self-host, as `body_write_stop`) does the same for notes saved before the
write stop: it puts the stamp in place of the stored text of every note, live or
trashed, trashed vaults included, whose CRDT state gives exactly that text back
(`Engram.Notes.BodyStampBackfill`, run by `Engram.Workers.BodyStampBackfillRun`,
next :30 of an odd UTC hour). Always `dry_run` first.

- **`on` cannot be undone.** The old bytes are gone, the state is the only copy of
  a stamped note, and `off` does not bring the text back. In prod it needs the
  owner's explicit yes and a database snapshot first. Record the snapshot's name
  with the run, and keep it until a `dry_run` and a body audit after the run are
  clean.
- **The column `content_ct` stays.** It is the one home of a text the state
  cannot carry: `.txt`, `.base` and other files, `.MD` in capitals, a canvas that
  is not one. Those notes are `kept`, with the reason in `why`, and are never
  emptied.
- `on` acts only while `body_from_state` and `body_write_stop` are both on;
  otherwise each tick logs `waiting` and the run keeps its place. So it needs the
  same rollback floor as `body_write_stop`. `dry_run` needs neither.
- Loki: `|= "body stamp backfill"`: `started`, `progress` each hop, `done` with
  the counts. `engram_prom_ex_notes_body_stamp_backfill_<count>` holds them too,
  valid once `..._completed` is 1; `..._dry_run` says which mode. `met` is the sum
  of the others.
- `failed` notes (`failed_why`, and a `body stamp backfill failed` warning with
  `note_hmac`, first 200) were not judged and keep their text: `moving` (saved or
  locked on every try), `rotating`, `owner_missing`, `error`: run it again.
  `unreadable` does not decrypt.
- Finished when a `dry_run` after an `on` run ends with `would_stamp` 0.
- `off` stops after the note in hand and forgets the run. Stamped rows stay and
  read right whatever the switches say; with `body_write_stop` off, a note's next
  save stores its text again.
- Disk: vacuum can reuse the space of the emptied copies. The table gets smaller
  only by the `note_bodies` repack (`dropped-column-toast-residue.md`).
- The engram-infra `service_flags/schema.json` needs the property first.

`body_repair` (`off`, `dry_run`, `on` or `undo`, default `off`) with
`body_repair_notes` (a list, default empty), both flags-only, repair the notes
whose two text copies contradict (Engram#3395; cause and rules:
`Engram.Notes.BodyRepair`). Only listed notes are touched, and a person picks the
right copy of each.

1. `dry_run` with a list of `note_hmac` values from the audit's `body drift audit
   mismatch` lines. Each note logs one `body repair note` line within the hour
   (the audit's tick, :37, not in hour 10).
2. Read the facts. Text: `replacement_only` (true: one character for each U+FFFD
   and nothing else), `changed_state`, `changed_body`, `edited_after` (`no` for
   text; CR is not compared). Canvas: `fields` counts what differs, `other` is a key outside the JSON
   Canvas standard, and `edited_after=unknown`: a device's edit from before
   Engram#2737 never reached the stored copy, so that copy may be the OLDER one.
   Ask the owner. In text, the stored emoji can be a neighbour the user
   deleted, not the one they kept.
3. `on` with `<note_hmac>:<seen>:stored` or `:state` per note, `seen` from step 1.
   A note whose row moved counts `changed_since`: start at step 1 for it.
4. Done when `body repair done` shows `repaired` for each. `not_found`: that many
   listed hashes match no note (the ones without a line). `not_confirmed`: look at
   the note, its two texts are in version history.
5. A device that was offline during a `stored` repair keeps its old file: the text
   hash did not change, so its catch-up skips the row. Ask the user to open or
   edit the note on that device.
6. `undo` with the same hashes puts the replaced text back, unless the note was
   edited since. `copy_missing`: no repair of that note finished.

A repair or undo of a markdown note stores its line endings as LF. Each repaired
note gets a `drift` version, so the key rotation of that user is refused until
Engram#1713.

A run happens once per change of either key. The engram-infra
`service_flags/schema.json` needs both properties first.

`body_keep` (`off`, `dry_run` or `on`, default `off`, flags-only) copies every
stored note body not proven equal to what the CRDT state projects into version
history, encrypted as it is, live and trashed notes alike
(`Engram.Notes.BodyKeep`, run by `Engram.Workers.BodyKeepRun`, next :30 of an
even UTC hour but 10). It changes no note. Always `dry_run` first.

- Loki: `|= "body keep"`: `started`, `progress` each hop, `done` with the
  counts. `engram_prom_ex_notes_body_keep_<count>` holds them too, valid once
  `..._completed` is 1; `..._dry_run` says which mode.
- `saved` and `already_saved` were read back and their hash compared.
  `not_saved` notes still need their stored body (`not_saved_why`, and a
  `body keep not saved` warning with `note_hmac`, first 200): `full` holds 20
  copies already, `unreadable` does not decrypt, others may pass on a new run.
- Every old text is in history when a `dry_run` after the `on` run ends with
  `would_save` and `not_saved` 0. That is a copy to go back to, not leave to drop
  `content_ct`: live notes counted `other_file` or `no_state` are still read from it.
- A user who holds a copy cannot rotate their key until #1713.
- `off` stops and forgets a run at the next tick. Copies already made stay.
- The engram-infra `service_flags/schema.json` needs the property first.

`tool_folder_cleanup` (`off`, `dry_run` or `on`, default `off`, flags-only)
soft-deletes the empty folders already stored under `node_modules`-like names,
and every empty folder of a vault over its plan's folder limit
(`Engram.Workers.ToolFolderCleanup`, at :02, two hours in three). Never a note
or file: a folder holding one stays. Always `dry_run` first.

- Loki: `|= "tool folder cleanup"`: `started`, a line per vault holding any with
  counts by tool name (`over-limit` for the others), then `done` or `stopped`
  with `removed`, `kept`, `vaults`, `failed`, `waiting`. Every line has the `op_id`.
- `on` takes two ticks. A plugin below `ToolFolderCleanup.safe_plugin/0` moves a
  folder the server stops listing to the trash on the user's disk, even one full
  of files Obsidian does not show. So the first tick raises the plugin minimum of
  each owner it would delete for (`ClientLocks.require_plugin/4`) and counts the
  vault as `waiting`; the next one deletes. Those owners' older plugins stop
  syncing until they update, for good: the minimum has no expiry and outlives
  `off`. Nobody else is refused. `ClientLocks.list_locks/0` names them;
  `ClientLocks.lift_plugin_requirement/2` takes one back, and only after an undo.
- Before `on` in prod: the rollback floor (`rollback-floor.md`) is at the first
  release that holds `ClientLocks.require_plugin/4`. An older one ignores the
  per-owner minimum and lets those plugins back in, and they trash the removed
  folders on disk. The engram-infra PR that sets `on` in prod waits for that raise.
  A rollback below that release needs the undo below first, for every vault the
  run named. `dry_run` needs none of this.
- A vault whose folders with notes or files alone pass the limit stays over it: a
  new note in a removed folder is then refused (`:folders_cap_reached`), where
  the empty folder took it before. Restoring from the trash still works. In the
  dry run, an `over-limit` vault line with `kept` above the plan's limit is one.
- A run cut short goes on from the last vault or page. A vault that failed is
  tried again, three walks at most; `waiting` uses none of them.
- Undo, per vault: `Engram.Folders.restore_op(user, vault, op_id)`. Any size,
  5,000 folders a transaction; one cut short is finished by running it again.
- The engram-infra `service_flags/schema.json` needs the property first.

`new_access_email` (boolean, default OFF, flags-only) emails a user when a
device is linked or an API key is created (`Engram.Workers.NewAccessEmail`),
and adds the time to the "app is connected" email, which goes out either way.
Token refreshes and an app connected in the last 30 days send nothing. A daily
cap per user limits the device and key emails (`@per_day` in the worker); access
beyond it shares one email up to an hour later. Off,
nothing is queued, and a job already queued sends nothing. The engram-infra
`service_flags/schema.json` needs the property first.
The "Recent access" list in settings does not depend on it: `Engram.SecurityEvents`
records every new and ended access, and is the one place that queues this email.

`plugin_update_email` (boolean, default OFF, flags-only) sends the "update your
plugin" email to a user still refused three days after the first refusal, once
per user and plugin floor and at most once per user in 90 days
(`Engram.PluginRefusals`). Off, each due user is logged
once: Loki `|= "plugin update email due"`. On prod it needs the owner's yes with
that count and the wording (`Engram.Mailer.send_plugin_update/3`).

`welcome_email` (boolean, default OFF, flags-only) sends the welcome email once
to each user who finishes onboarding (`Engram.Workers.WelcomeEmail`). People who
finish while it is off are never mailed later. Turn it on at least 7 days after
the release that brought it: from then on no account that finished before the
release can qualify. On prod it needs the owner's yes with the wording
(`Engram.Mailer.send_welcome/2`), which tells the user to install the plugin,
also when they came from it.

`body_drift_audit` (boolean, default OFF, flags-only) runs the read-only
`Engram.Notes.BodyDriftAudit` over every note, live and trashed, once per flip
(`Engram.Workers.BodyDriftAuditRun`, a worker-node job; starts at the next
:37, except 10:37 UTC, which is the daily reindex's). A deploy or restart
resumes it; `false` or absent stops it after the note in hand, forgets its
progress and re-arms it. To run it again after a
finished run, leave the flag off until `body drift audit re-armed` is logged
(the next such tick); turned on sooner, the old result stands and nothing runs.
The engram-infra `service_flags/schema.json` needs the property before the
flip PR.

- Loki: `{service_name="engram", env="prod"} |= "body drift audit"`. Expect
  `started`, `progress` every 1,000 notes, then `done` with
  `result=completed` (or `stopped` with `result=flag_off`). `started` with
  neither ending: still running, or it died. `started` and the ending carry
  `run_id` and `started_at`, so two runs cannot be confused.
- Prometheus: `engram_prom_ex_notes_body_audit_completed` is 1 once it
  finished. Trust it only from an instance whose
  `..._body_audit_started_at_unix` is later than your flip: a second worker
  node can still report an earlier run.
- Pass, all of: completed; `unexplained`, `tail_unexplained`,
  `canvas_blank_with_body` (the board is only in the stored body),
  `frontmatter_lost_comment`, `frontmatter_lost_repeated_key`,
  `frontmatter_lost_number_text`, `frontmatter_lost_other_text` (below), `errors`
  and `null_state_with_content` 0; the same gates over the trashed notes
  (`trashed_unexplained`, `trashed_null_state_with_content`, ...) 0;
  `unmet` and `counted_under_pressure` 0, with `total` not 0. (`unreadable` and
  `null_state` in the log line; `error_reasons` says why, `classes` counts the
  explained mismatches.) Up to 20 notes per failing gate log
  `body drift audit mismatch` with `note_hmac` and the gate as `reason`.
- Why a note differs is in that same line, as a fixed name and counts, never
  its text, ids or keys: `drift_reason` (each name: `Engram.Notes.DriftReason`),
  `only_in_body` and `only_in_state` (cards and edges, or lines, one side
  lacks), `nodes_*`, `edges_*` and `*_bytes` per side, `keys_only` (the state
  holds top-level keys and no card) and `device_empty` (a device shows that
  canvas with no card today). `created` is `before_2026_12` or `since_2026_12`.
- For the cause of an unexplained note, the same line has `hash_of`: whose text
  the row's `content_hash` is, `state` (CRDT copy), `body` (stored copy) or
  `neither` (also a hash under a rotated key). The save that set the hash wrote
  that copy. A text note also has `changed_state` and `changed_body`: per side,
  the changed `lines`, how many are `tasks` or hold `links`, and the differing
  characters counted by kind (`letter`, `digit`, `quote`, `nbsp`, `replacement`,
  `control`, ...: `Engram.Notes.DriftReason.changed/2`). Two more `quote` in
  `changed_state` and all else equal points at lost quotes.
- Every unexplained note is counted by why, past the logged ones too:
  `drift_reasons` in the `done` line (`kind.reason.age=count`, adding up to
  `unexplained` plus `tail_unexplained`), `reasons` in the saved row, and
  `engram_prom_ex_notes_body_audit_unexplained_by_reason{scope,kind,reason,age}`.
  The log takes 20 notes per reason, 200 for a text note or a canvas with cards
  only in the stored body.
- `at_risk`: notes a save may drop something of, since only the stored body holds
  it. It errs high: all of the body must provably be in the CRDT copy, in the same
  order, for a note not to count. At risk, not lost: what a user deleted before the body caught up looks the
  same. Of them, `canvas_board_only_in_body` (no card in the CRDT copy;
  `canvas_board_beside_keys` with top-level keys there),
  `canvas_cards_only_in_body` (the CRDT copy lacks some) and
  `property_only_in_body` (`property_and_text_differ`: the other text differs
  too). `properties_only_in_body` less `properties_unshown` is how many properties
  the next save removes for good. `properties_unreadable`: notes whose properties
  cannot be compared. Each also as `trashed_*`; none is a gate of its own, each
  such note already fails one.
- `frontmatter_quotes_only` (own gauge, `trashed_*` too; no gate): the stored
  YAML holds a text value, a property's own or one in its list or map, without
  the quotes the CRDT copy writes (`.5`). No
  character is lost, but it is a type change: readers of the stored body see a
  number. Before 0.122.0 we wrote it so. A result stored before this class
  existed reads 0 here and counts such notes as `unexplained`.
- A canvas with the same data in other JSON is `canvas_format_only`, no gate.
- A canvas whose stored copy is empty while the CRDT copy has a board, or
  top-level keys such as `metadata`, is `canvas_never_stored`, no gate, if the
  row is at its first version: an old plugin checkpoint never wrote the stored
  copy, and the CRDT copy holds all there is. Saved since, the empty copy may be
  a save's, so it stays `unexplained` (`body_never_written`). A result stored by
  a build before this class counts both as `unexplained`.
- `canvas_shown_empty`: canvases with cards, in either copy, that a device shows
  with none. With `canvas_shape_heal` off it is the only count of a board the state holds
  just as old text.
- The parsed frontmatter is equal in all four `frontmatter_lost_*`, but the
  stored YAML holds text the CRDT does not. `comment`: a `#` comment.
  `repeated_key`: a key, at any depth, repeated with another value (the first
  one won). `number_text`: a number written with other characters than ours,
  which for a version, a postcode or an id is the value (`1.10` became `1.1`,
  `01234` became `1234`). `other_text`: an anchor, an alias or a tag, or a block
  the check cannot read (over 32 KB), so loss is possible, not proven. Quotes,
  spacing, list style and the spelling of null, true and false are
  `frontmatter_format_only`, no gate. Dates and times are text to our parser,
  so theirs never changes.
- A `done` line without the `frontmatter_lost_*` or the `trashed_*` counts is
  NOT a pass: an older build wrote it. Without `trashed_scanned` the
  trash was never read, and a restored note's only text can be in `content_ct`: not enough to stop writing or drop it (Engram#3039).
- `unmet` is the coverage gate: the notes that existed when the run began
  (`total`) less those of them the one walk met. 0 proves none was missed.
  Anything but 0 is a fail. Above `total` less `total_end`, a note was missed
  for certain: find out why. Otherwise (deleted for good before the walk
  reached it, or missed; below 0, committed late) run it again. (A note created
  in the 5 minutes before the start is walked, but in neither number.)
- The start count waits up to 10 minutes for a quiet database. A run that
  gave up waiting has `counted_under_pressure` 1 (and logged `body drift audit
  counted under pressure`): its `unmet` proves nothing, so it is a fail. Run it
  again.
- `scanned` against `live`, and `trashed_scanned` plus `trashed_no_body` against
  `trashed_total`, are for orientation only: a note counts where it was when it
  was read, the totals are taken at the end, so they differ by what was
  created, trashed, restored or deleted during the run.
- Changed with the trashed counts: a live note deleted for good during the run
  counts only as `gone`. Before, it was in `scanned` and failed `errors`. The
  other live counts mean what they did, so they compare with an older run's.
- Deploying a build with newer gates while the flag is on drops the older
  build's row (`re-armed`, or `stopped` with `result=older_build`) and starts
  the audit again with no new flip. During a rolling deploy that can repeat
  until the last old node is gone. Read-only, but judge only the last `done`.
- Not compared, so not proven by a pass: `scanned` minus `compared` is
  `tail` (edits not yet checkpointed; only their last checkpoint is
  compared) + `tail_only` (no state and no stored body) +
  `state_only` (saved without a stored body, `body_write_stop`) + `not_projectable` + `empty` +
  `null_state_with_content` + `errors`; the same for `trashed_*`.

`body_audit_leftovers` (boolean, default OFF, flags-only) makes the
`body_drift_audit` run also count leftover properties: values stored in the
CRDT copy that the note's text does not show (#3139,
`Engram.Notes.LeftoverProperties`). It does nothing while `body_drift_audit` is
off. In prod it needs Todd's yes.

- Off: no extra work per note and no `leftover_*` anywhere. A `done` line or a
  row without them did NOT count them; that is never a 0. A deploy, or turning
  it off, keeps the audit's result and never starts the audit over.
- Turning it on starts the audit over, counting, also after a finished run
  (`re-armed`, or `stopped` with `result=leftovers_on`). Do it only once every
  worker runs a build that knows the flag: an older worker drops the count from
  the row, and the audit starts over again.
- Turned off, the row loses the count at the next hop or tick. Its gauges keep
  their last value until that worker restarts.
- Result: `leftover_*` in the `done` line, and the gauges
  `..._body_audit_leftovers_leftover_*`, valid where
  `..._body_audit_leftovers_completed` is 1. Live notes only, as notes,
  properties, users and vaults, each for `reserved_name` (a name the old code
  skipped), `other`, `raw_text` and `any`. `leftover_unreadable`: notes with
  edits that could not all be read; they are in no other count, nor are the
  notes in `errors`. No gate of the audit.
- Not proof of a loss: a delete or rename racing an edit leaves one too, and so
  does the web's Remove button on a property kept as raw text. It can also be too
  low: later saves, rebuilds and compaction erase leftovers, so 0 where
  `crdt_compaction` is on (staging) proves nothing.
- A value the stored body shows and the CRDT text does not is in
  `properties_only_in_body`, never in both. The stored body may still show a
  value counted here when a side's properties cannot be read whole, or when only
  an edit not yet checkpointed hides it.

`keyword_read` (`"sparse"` or `"tantivy"`, default env `KEYWORD_READ`, then
sparse; DB row fallback on self-host) is the store keyword searches read
(`Engram.KeywordStore.read/0`). `"tantivy"` reads kwsearch only on a node whose
feed is on (`KEYWORD_FEED=on`); a kwsearch error, timeout or `not_ready` falls
back to the sparse store while that is still written. Flip it by a reviewed flags
PR with its revert PR open; rollback is `"sparse"` (or removing the key). The
engram-infra `service_flags/schema.json` needs the property before the flip PR.

`keyword_sparse_write` (boolean, default true; DB row fallback on self-host):
`false` stops the keyword vector writes to the sparse store
(`Engram.KeywordStore.sparse_written?/0`). Ignored unless reads are `tantivy`.
Runbook, and the irreversible drop that follows:
`docs/context/qdrant-keyword-vector-drop.md`.

`name_reads` (retired in release P, with `path_write_stop`: once P's drop
has run there is no stored path key to read, so names are always on) was release
M's read switch (`Engram.Notes.Location.on?/0`). `false` reverts a note's
shown path to its stored path wherever the two would agree (every row L can
read is shown as L shows it). It does NOT turn off: the folder-chain reads
(still one statement per batch), the derived path of a note under a folder
moved without a cascade (S5, the latch), the derived path of a note with no
stored path (release N's shape, which has no other), and the by-name lookup
arms in a vault holding either. It also turns off the S3 wire extras
(`folder_id`/`name`), attachment name reads (`Engram.Attachments.Location`)
and new uncascaded folder moves (`Engram.Folders.WriteStop.on?/0`). It takes effect within the flags poll.

The owner-run boot steps' kill switches (booleans, default on, flags-only: a
DB override is refused) are read once per boot for every pending step, before
the reader starts, by `Engram.Release.BootStep.run_all/3` through
`Flags.read_once/2` (3 s budget; unreachable or timed out = the step's
default, on for every step below). `false` stops that step; it takes effect at
the next boot. A step that ships `default: false` (`BootStep`) runs only once
its key says `true`. All steps share one 15 s budget per boot; what does not
fit defers to the next boot. Each pending step logs
`<step> flags read source=<appconfig|file|none> value=<true|false|absent>`
(`:boot` info, ships to Loki):

| Key | Stops |
|---|---|
| `folder_path_hash_drop` | release K's drop of `folders.full_path_hmac` (`Engram.Release.FolderHashDrop`) |
| `notes_shape_relax` | release L's relax of `notes_kind_shape_v4_check` (`Engram.Release.NotesPathExpand`) |
| `notes_name_unique_build` | release L's build of `notes_name_live`. Without that index the path write stop stays off and `notes_path_contract` waits. Default on since 2027-01 (Engram#3055), so a self-host with no flags source reaches the SaaS shape by itself |
| `notes_manifest_name_build` | release L's build of `notes_manifest_name` |
| `notes_path_contract` | release P's drop of the live `notes.path_*` indexes and link-key columns (`Engram.Release.NotesPathContract`) |
| `index_contract` | SQL phase 2 T2a's old index drops (`Engram.Release.IndexContract`); they also wait while the flags source is unreadable |

`reindex_c3` and `index_key_swap` are flags-only, default OFF, and not boot
steps: `true` lets the one-off `Engram.Release.IndexWindow` rebuild SQL phase
2's C3 indexes, or swap the `name_terms`/`chunk_points` primary keys onto
their covering indexes. `false` or absent stops a running rebuild; a running
swap reads no flag. `index_window_abort: true` wins over both switches
(`docs/context/oban-jobs-reindex.md`, "Reviewed one-off").

`path_write_stop` is flags-only but read at runtime, per write (not a boot
step): default on, release N's live note writes store no `notes.path_*`
(`Engram.Notes.PathWrites`); `false` stores paths again, no repair needed.
Once release P's drop has run (`Engram.Notes.PathWrites.contracted?/0`) it
is ignored: live writes store no path and the manifest reads by name
whatever any flag says. Once any keyless (pathless) note exists, the
rollback floor must never drop below release M (0.99.0), whatever
`path_write_stop` says: nothing older than M reads them.

`chunks_write_stop` is flags-only, read per index write: default on, the
index pass stops writing `chunks` (step 2 of retiring it,
`Engram.Indexing.ChunkRows.write_chunks?/1`) once the rollback floor is at or
above `ChunkRows.reads_release/0` and the `chunk_points_backfill` ledger is
done; until both hold it changes nothing. `false` writes `chunks` again from
the next index of each note, no repair needed: readers stay on
`chunk_points`, and a stopped write deleted the note's `chunks` rows, so none
is stale.

`analytics_raw_retention` is flags-only, read per prune run: default on,
`Engram.Workers.AnalyticsEventsPrune` deletes the high-volume raw events
(`mcp_tool_called`, `mcp_oauth_token_issued`) after 90 days; `false` keeps
them two years like every other event.

`paused_accounts` is flags-only: `[{"id": <uuid>, "until": <UTC ISO 8601, ends Z>}]`,
at most 1000, `until` at most 30 days ahead (`ClientLocks.max_expiry_s/0`;
an entry past it is ignored and logged once per node). `Engram.ClientGate.paused/1` (HTTP, socket join, the +61 s
`QuarantineDisconnect` job) treats a user as paused if the billing-override
quarantine row says so OR the id has an unexpired entry. `until` is judged
against the clock on every read, so an expired entry needs no revert PR.

## Sources

| Env | Source | Env vars |
|-----|--------|----------|
| SaaS prod | AWS AppConfig Data API, task role | `SERVICE_FLAGS_APPCONFIG_{APPLICATION,ENVIRONMENT,PROFILE}`, `AWS_REGION` |
| Staging | file, re-read every 60 s | `SERVICE_FLAGS_FILE=/etc/engram/service_flags.json` |
| Self-host, test | none: no reader starts | neither |

AppConfig: `StartConfigurationSession` once, then `GetLatestConfiguration`
every 60 s with the next-poll token. An empty body means unchanged. Any
failure (including the BadRequest of a token past its 24 h life) drops the
session and the next poll starts a new one. ex_aws has no AppConfig Data
service (its endpoint table has no `appconfigdata`), so Req signs the call
(SigV4, signing name `appconfig`) with credentials from ex_aws's chain, the
same task role S3 and KMS use.

## Precedence

One place, `Overrides.fetch/1`, which every `ServiceConfig.get/2` of an
allowlisted key goes through (`PluginVersion.effective_minimum/0` included,
which still judges `plugin_floor`'s `expires_at` on every read):

| | flag key | any other key |
|---|---|---|
| source configured (prod, staging) | flag > env > default; **DB rows ignored** | DB override > env > default |
| no source (self-host) | DB override > env > default | DB override > env > default |

"env" is the existing non-DB path (`ServiceConfig.env/2`: app config, then
the caller's default); a key absent from the file never skips it. The file
cannot set a key outside the allowlist: it is dropped as unknown and that
key's DB row still applies.

Where a source is configured, `ServiceConfig.override/3` and `clear/2` (and
so `ClientLocks.lock_plugin_version` and `lift_plugin_lock`) return
`{:error, :managed_by_flags}` for a flag key. Self-host keeps the DB path for
every key except `paused_accounts`.

**Stale DB rows.** A row left under a flag key from before flags shipped is
ignored, never deleted (no manual command needed). Each node logs it once per
key when it reads the table: `db override ignored, managed by flags key=<key>`
(`:data`, warning). To act on one, put the value you want in the file.

`ServiceConfig.effective/0` lists every key's value in force on that node and
its source (`:flags`, `:db`, `:env`).

## Fail-safe

- Source unreachable, or the document is not JSON, has a duplicate key at any
  depth, or is not an object: the last good map stays, with one warning per
  state change (`service flags source unreachable` / `service flags document
  invalid`, then `service flags source healthy again`), not one per poll.
- A node that has never loaded (boot with the source down) serves an empty
  map: flag keys read env and defaults (not DB rows) until the first load;
  once one has loaded, the last good map stays.
- A body over 256 KB (file or AppConfig) is an invalid document.
- An unknown key is dropped; a bad value keeps that key's previous value
  (a `plugin_floor` expiring more than 30 days ahead counts as bad).
  One `service flag rejected key=...` error line each; the other keys apply.
- The map lives in `:persistent_term` and is written only when it changes (a
  put is a global GC). Reads are one lookup and never query.
- The reader never touches the database.

Each node polls on its own, so nodes converge within one poll (60 s) of each
other. There is no cache to evict: `fetch/1` reads the term directly.

## Flip procedure

1. On an engram-infra branch, edit `main/envs/<env>/service_flags.json`
   (`prod` or `staging-fastraid`). Run `bin/check-service-flags`.
2. Open the PR, comment `/tf-plan`, get it reviewed, merge. The main-push
   apply deploys it (prod: a new AppConfig hosted version and deployment;
   staging: the `engram-saas` container is recreated). Merge rules and
   rollback are in engram-infra `docs/context/service-flags-as-code.md`.
3. Revert = a revert PR, applied the same way.

## First prod check after a release

Every successful load (the node's first, and each change) logs one line,
`:lifecycle` category at info level. `:lifecycle` is one of the info
categories shipped to Loki (`Engram.Logger.Category` `@info_to_loki` and the
Fluent Bit route), so it is visible in prod without being a warning:

```logql
{service_name="engram", env="prod"} |= "service_flags_loaded"
```

`service_flags_loaded source=appconfig keys=<n> version=<label> first=true`,
one per task within a minute of boot. `version` is the AppConfig version
label (`unlabelled` if the hosted version has none) or, on staging, the
file's mtime in unix seconds. No line: look for `service flags source
unreachable` / `service flags document invalid`.

## Verify a flip

Each node logs one line per changed key, `:data` category, warning level
(ships to Loki):

```logql
{service_name="engram", env="prod"} |= "service flag changed key=<key>"
```

e.g. `service flag changed key=trash_purge old=false new=true source=appconfig`.
A node that has just booted compares against nothing, so it logs `service flag
loaded key=<key>` at info instead, one line per key with its starting value.
Expect one line per running task (web and worker) within about a minute of
the apply. `paused_accounts` logs counts and HMAC-hashed ids, never a raw id:
`old=1 new=2 added=[<hash>] removed=[] source=appconfig`; match a user with
`Engram.Crypto.HMAC.hash_user_id/1`. No line at all within two minutes:
search the same stream for `service flags source unreachable`,
`service flags document invalid` and `service flag rejected`.

A newly paused or lifted id has its sockets dropped
(`SessionInvalidator.disconnect_user/1`) by every node that sees the change.
A node's first load (boot, or after a reader restart) drops every paused
id's sockets and rechecks the floor, since sockets may have joined first;
expiry alone is noticed on the client's next request or join, and logs
`service flag paused_accounts entry expired, ignored user=<hash>` once per
node.

## Runbook: pause an account (`paused_accounts`)

Replaces `ClientLocks.quarantine_user` rpc on prod and staging. Add
`{"id": "<user uuid>", "until": "<at most 30 days ahead, UTC, ending Z>"}`;
lift by removing the entry, or let `until` pass. The user gets
`account_paused` (HTTP 403, join refused) from the first node that polls.

## Runbook: plugin floor (`plugin_floor`, `plugin_floor_enabled`)

Replaces `ClientLocks.lock_plugin_version` / `lift_plugin_lock` rpc. Set
`plugin_floor` to `{"min", "update_to", "expires_at", "reason"}` (the
checker enforces `update_to >= min`, a 1..200 byte reason and `expires_at` at
most 30 days ahead); `plugin_floor_enabled: false` ignores any lock. A
change drops `user:` sockets below the old or the new min
(`ClientLocks.recheck/1`, as the rpc did) so they rejoin against it. Check
the published plugin version and the Tempo client versions first, as
`Engram.Admin.ClientLocks` describes: nothing checks `update_to` against the
manifest on this path.
