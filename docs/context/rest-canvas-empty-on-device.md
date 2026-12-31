# Context Doc: a REST/MCP-written .canvas lands EMPTY on every Obsidian device

_Last verified: 2026-11-29_

## Status
Fix built, not shipped (see Fix). Was open, pre-existing (not caused by release N). Found in the release N staging
table, row 15, finding F4. Server copy is intact; device copy is wrong; data
loss is latent (needs a later local edit).

## What This Is
A `.canvas` has two incompatible storage shapes in its CRDT room, and the
server and the plugin each use a different one:

| Written by | Room doc (Yjs) | REST GET body / `notes.content` | What a fresh device writes to disk |
|---|---|---|---|
| REST or MCP (`write_note`, `create_note`) | JSON in the **Y.Text**; `nodes`/`edges` Y.Maps EMPTY | full JSON | `{"nodes": [], "edges": []}` (EMPTY) |
| Obsidian plugin | structural: `nodes` Y.Map populated; Y.Text EMPTY | EMPTY (len 0; vestigial for canvas by design) | correct canvas |

- Server side: every REST/MCP/web write enters the doc through
  `maybe_merge_crdt` (`lib/engram/notes.ex`, ~line 4079) ->
  `CrdtBridge.merge_plaintext_into_doc` (`lib/engram/notes/crdt_bridge.ex`).
  That merges plain text into the Y.Text, for a canvas byte-exact. It never
  builds the structural maps.
- Plugin side: a `.canvas` is pulled ONLY through the room
  (`src/sync.ts`, the `crdtOwnsBody` / `isCanvasPath` branch, comment
  "Canvas converges via the Yjs handshake ONLY"; ~line 12339-12357 at 1.40.0,
  ~13095 on main 2026-11-29). It projects the file from the Y.Maps via
  `projectCanvas` and never writes REST `content` to disk. Empty maps ->
  empty canvas.
- Content hashes agree everywhere (manifest, GET, DB), so no drift check fires.

## Evidence (staging, throwaway account, plugin 1.40.0, Obsidian 1.12.7)
- Device A creates `plugin.canvas`; REST creates `rest-lf.canvas` and
  `rest-crlf.canvas` (same valid JSON, LF and CRLF). Room probe: plugin
  canvas `text_len=0 nodes_map=1`; REST canvases `text_len=99/103 nodes_map=0`.
- Fresh device C on the same vault: `plugin.canvas` JSON-equal to what A
  wrote; BOTH REST canvases are `{"nodes": [], "edges": []}`. LF fails too,
  so it is not a line-ending issue.
- Idle 120 s on the fresh device: no echo upload. Hashes, Y.Text lengths and
  versions unchanged, 0 revisions.
- `.base` files are unaffected: they land byte-for-byte equal (CRLF kept).
- Not keyless-specific: N did not touch crdt_bridge, line_endings,
  crdt_checkpoint or the merge path (`git diff fbf111b13 b5e2688b9`). That a
  KEYED REST canvas behaves the same is code-read only, NOT device-tested.

## Why it is data loss
The device now has an empty canvas on disk while the server holds the real
one. Idle, nothing happens. The first local edit on that device (the user
adds a node to the "empty" board) pushes the empty structure plus the new
node through the room, and the REST JSON is gone from the user's point of view.

## Fix (built on branch `fix/canvas-crdt-shape`, server side)
- `Engram.Notes.CanvasCodec` ports `seedCanvasInto` / `projectCanvas` /
  `canvasIsEmpty`. Cross-codec fixtures: `test/fixtures/canvas/`, plugin
  `scripts/canvas-cross-codec.ts gen|check`.
- Write: every merge picks its ingest by `CrdtBridge.shape/1`; a canvas goes
  into the maps. Text that is not a canvas leaves the doc untouched and is
  stored as is (the plugin's REST fallback).
- Read/checkpoint: `CrdtBridge.projectable?/1` + `project/2` replace the
  `.md` gates, so `notes.content` holds the board's JSON. A canvas stored as
  "" is rebuilt from the doc on read until a checkpoint stores it.
- Heal: `CanvasHeal` on bind and the `CanvasShape` sweep, both behind
  `canvas_shape_heal` (default OFF). Before a change, two linked history rows:
  the stored body (actor `canvas_heal`) and the board the heal writes (actor
  `canvas_heal_result`, `restored_from_id` -> the first). With an empty
  stored body the first row is the board as the doc held it (text and maps).
  Only the sweep repairs JSON in the text; a bind judges nothing there, so an
  open costs the same as with the switch off. A board that stays open in some
  device is repaired by the first pass after its room closes.
  Both also seed a doc that never held an op from a board only the stored
  body has (`body_seeded`, #3136): a card added to that blank-looking canvas
  replaced the board. A board the user emptied keeps its ops, so it is not
  seeded.
- The heal skips a text-seeded board whose stored body contradicts the state
  (another value, or a card only the body has): counted `conflict_skipped`,
  logged by hashed id (`canvas heal skipped`), left for a person. It stays
  shown empty on devices.
  The text and the maps are compared the same way, and so is a board only the
  stored body has (an id twice would lose a card). A bind remembers that verdict
  per content hash (`:canvas_conflict` cache, per node).
  Contradiction also covers: an element with no id or an id twice, and two
  overlapping cards of both copies stacked the other way round.
- A `reprojected` board keeps its CRDT state bytes; only `content_ct` is filled.
- A repaired board takes a seq and is pushed once even if its text did not
  change (`CanvasHeal.repaired?/3`, asked by the checkpoint), without an embed
  job, also if the switch is turned off between the repair and its checkpoint. Before that, idle devices kept the empty board.
- Every repair writes under client id 1, the lowest, through one function
  (`CanvasHeal.repair/6`). A merge keeps the higher id's write of a card, so a
  device edit the repair did not see (still in the update log, or made
  offline) wins in either order, except for the card and edge order (accepted risk
  below). The version fence cannot see such an edit: an
  append to the log moves no version. The copy it writes into holds the whole
  doc, so the id's clock goes on and no op is dropped as known. The sweep's
  checkpoint refuses a row whose state moved since the repair read it
  (`captured_state:`), so two repairs never store rival ops under that id.
- Sweep brakes: `Throttle.pressure/0` before a pass, each window and each heal,
  and a 200 ms pause per heal.
- Undo (by hand, `canvas_shape_heal` off first):
  `bin/engram rpc 'IO.inspect Engram.Notes.CanvasUndo.run(since: ~U[...])'`
  (or `note_id:`), dry run unless `dry_run: false`. Writes the old stored body
  back through the normal save; never touches a board changed since the heal;
  cards only the state held are removed (kept in history). No force option.
  Refused under a key rotation lock (`rotation_locked`). `restored` is said only
  after a read-back; `note_id:` uses the (note_id, inserted_at) index.
  After a key rotation the old copies count `copy_unreadable` (#1713).
- A move of a canvas keeps its doc as is (`unedited_canvas/3`): re-ingesting a
  stale stored body would delete nodes added since.
- A blind (no `base_hash`) MCP or API-key write to an existing canvas is
  refused like markdown (#2480): it would reconcile away nodes it lacks.
- Deliver-out and the room announce cover canvases (`projectable?`), so an
  open board gets a REST write live.
- Accepted risk: projection and heal take the UNION of the maps and the JSON
  left in the Y.Text (maps win per id). A node deleted from the maps while
  the old JSON still sat in the text comes back. Chosen over losing data: the
  union is what recovers a board a device edited while it looked empty. The
  same for a card or edge deleted on a device from a board only the stored
  body held.
- Accepted risk (#3282): an order change (card brought to the front) made on a
  board whose maps were empty, and not seen by the repair, is reverted (cards
  0 of 96 kept, edges by reading). The order is an array: the lowest client id
  comes first. Contents of cards and edges, and card moves, are not affected.
- Before restoring the database to a point before a repair, switch
  `canvas_shape_heal` off: a second repair could reuse clocks of client id 1
  that devices already hold (by reading, not reproduced).

## A rename between `.canvas` and a text type (#3492)

`Notes.rename_note` and `move_note` convert the doc in the write's own
transaction (`CrdtBridge.convert_doc/4`), so the doc holds the text in the shape
of the new type before a client can seed it.

- The old half stays in the doc. The root map `engram_retyped` says which half
  is the note's. For a canvas so marked, never read the `content` text: ask
  `CanvasCodec.board_text/1`, not `CrdtBridge.body_of/1`. The change feed reads a
  raw row with no path and projects it as text, so it asks the mark as well.
- The mark holds the hash of the text at the conversion. A rename back of a note
  nobody edited takes the other half as it stands, with edits made offline.
- Known gap: an edit in the old shape that arrives after the conversion (an
  offline device, a client not yet told) stays in the old half. It shows only
  after a rename back of an unedited note. If the note was edited, a rename back
  writes over that half, and its text goes to the note's history first
  (`DriftedBody.keep_text/3`, by the hash of the left half in the mark).
- Notes renamed before this fix are not repaired: a device may have seeded its
  own copy and not sent it yet, and a second insert doubles the text. The guard
  of #3491 (`BodyDrift.only_stored?/5`) keeps their text.

## Fix direction (as first written)
Pick ONE door, do not patch per caller:
- Server: on a canvas write in the merge path, seed/update the structural
  Y.Maps from the parsed JSON (the shape the plugin already reads), or
- Plugin: when a canvas room has Y.Text and no maps, seed the maps from that
  text once (and push), the same way a migrated REST-era canvas is seeded by
  its first opener.
The server-side fix covers every client (web, MCP, future ones); the plugin
fix leaves the server holding two shapes. Also decide what REST GET returns
for a plugin-created canvas (today an empty body).

## Gotchas
- Adding a REST/MCP write for ANY non-markdown type: check which Yjs shape
  the plugin reads for that extension before routing it through
  `maybe_merge_crdt`. Plain-text types (`.base`) are fine; structured ones
  (`.canvas`) are not.
- An empty REST body for a plugin-created canvas is expected, not a bug in
  the read path; do not "fix" it by writing `content` to disk in the plugin
  (the sync.ts comment explains why that stamps stale canvases).
- A test that only compares server hashes will pass. Assert on a second
  device's DISK file.

## Failed Approaches / Dead Ends
- Suspected CRLF handling first: ruled out, the LF canvas empties too.
- Suspected keyless rows (release N): ruled out by code diff; same path on M.

## References
- `lib/engram/notes.ex` (`maybe_merge_crdt`), `lib/engram/notes/crdt_bridge.ex`
- Plugin `src/sync.ts` canvas pull branch, `projectCanvas`
- `docs/context/crdt-lineage-doubling.md`: the same `maybe_merge_crdt` door,
  one-encoder rule for REST text into the doc
