# CRDT lineage generation: compacting a bloated doc without doubling it

_Last verified: 2026-12-10_

Spec: `docs/superpowers/specs/2026-12-10-crdt-compaction-epoch.md`. Code:
`Engram.Notes.CrdtGeneration` (the rule), `Engram.Notes.CrdtCompaction`
(compact and rebase), `Engram.Workers.CrdtCompact` (the job).

## Why it exists

Yjs merges by op identity. A doc rebuilt from its own text is a new lineage:
merged with any copy of the old one, it doubles the text. That is how the
checkpoint flatten broke (#958, removed in 0.60.1, see
`crdt-lineage-doubling.md` "Second mechanism"). Compaction is that same
rebuild, made safe by one rule: **bytes of one lineage never meet a doc of
another**, in either direction.

## The rule

- `notes.crdt_generation` (default 0). Only a compaction bumps it, in the
  statement that writes the rebuilt state.
- Every client frame carries `gen`; **absent means 0** (every released
  plugin). The server compares it with the doc the bytes would meet: the
  room's own generation (fixed at bind, cached with the pid) or the row read
  that builds the reply. Behind: `lineage_stale` with the current `gen`.
  Ahead: `room_unavailable`.
- Server-side writers check it too: the room tail append (SQL, same
  statement), the checkpoint (`generation:` opt, default 0), the deliver
  push into a live room (in the room), the per-vault fan-out
  (`note_yjs_update_gen` for gen > 0, an event old plugins ignore).
- REST and MCP write plaintext: `PreImageFence` (seq + state nonce) makes a
  writer that read the old state retry on the new one. Nothing more needed.

## Recovery

A stale device sends its whole doc once (`crdt_rebase`). The server merges
it into the archived old lineage (`crdt_lineage_archive`, 90 days, exact
Yjs merge), three-way-merges only the unsynced difference onto the current
text through `Notes.rmw_note/5`, and stores the merged state back as the
archive in the same transaction. That last step is what makes it exactly
once: a retry merges to the archive's own text and is `unchanged`. Then the
device drops its doc (no tombstone) and adopts (`crdt_doc_state` with
`adopt: true`).

## Traps

- **The generation must live with the doc.** Clients store it in the doc's
  own IndexedDB database and clear the doc before recording the new value.
  An old doc tagged with a new generation merges the lineages (#958 again).
  The server's backstop: a rebase doc holding a newer generation's server
  client id is answered `lineage_current` and never merged.
- **A struct default is not a generation.** `Note.crdt_generation` defaults
  to 0; a narrow select that omits the column reads 0 for a compacted note.
  It is in `@note_meta_fields` and `@bind_fields` for that reason; add it to
  any new narrow select that rebuilds or writes a doc.
- **A fenced socket must not stay an observer**, or the room pushes it every
  update of the other lineage. `CrdtChannel.fence_room/4` releases it.
- **The job is off twice**: the `crdt_compaction` flag (flags-only) and
  `CrdtGeneration.@min_plugin_version` (1.43.0, the first plugin release
  that speaks `gen`; the job runs only while the plugin floor is at least
  it, and the floor was raised to 1.43.0 with it). The floor alone is not enough: pre-1.29 mobile sockets
  report no version, which is why the fence, not the floor, is the guarantee.
- **One compaction per retention window.** A note with a live archive is
  skipped, so a device is never more than one lineage behind.

## Database restore (generation goes down)

- Never `gen + 1`: `CrdtGeneration.next/2` floors the new generation with the
  clock in ms, so a compaction after a restore never reissues a number a
  device already holds for another lineage. Generations are sparse: never
  loop over a generation range (`of_lineage` checks only `current`).
- A client ahead of a room gets `room_unavailable` with the room's `gen`.
  Clients treat any generation mismatch as a hint and ask the server's row:
  equal means a late frame; lower means a restore, so they keep the local
  text as a conflict copy and adopt the server lineage without merging.
