# CRDT compaction with a lineage generation

_2026-12-10. Status: approved to build (Todd). Flag default OFF; prod enable needs Todd._

## Problem

Every server write used to mint its Yjs ops under a fresh random client id,
and each id leaves 25-29 bytes GC can never remove. Prod holds 66 notes with
1,000-2,500 client ids (one at 7x content, one at 45x). The stable server
client id (`fix/crdt-stable-server-client-id`) stops new accretion. This spec
shrinks the notes that are already bloated.

The only way to drop dead client ids is to rebuild the doc from its text: a
fresh lineage. #958 (removed in 0.60.1) did exactly that and duplicated text,
because a client or room still holding the old lineage merged it back in. Yjs
merges by op identity, so two lineages that encode the same text union into
the text twice. Nothing can dedupe that after the fact.

So the rule is: a rebuild is only safe if **no byte of the old lineage can
ever meet a byte of the new one**, in either direction, anywhere. This spec
makes that a fenced protocol property instead of a hope.

## Protocol: the lineage generation

Called "generation" in code (`crdt_generation`, wire field `gen`) because
`epoch` is already taken by `DocUpdateDedup` and the file-time code.

- `notes.crdt_generation integer NOT NULL DEFAULT 0`. Every existing note is
  generation 0. Only compaction bumps it, by exactly 1, in the transaction that
  writes the rebuilt state.
- Every client frame that carries or asks for Yjs bytes for a note carries
  `gen`. **An absent `gen` means 0.** That is what every released plugin, every
  open SPA tab from before the deploy, and every script sends, and it is
  correct for every note until it is compacted.
- The server compares the frame's `gen` with the generation of the doc the
  bytes would meet. Equal: proceed. Client below: refuse with
  `{reason: "lineage_stale", gen: N, doc_id}`, merge nothing, send nothing.
  Client above (only possible after a DB restore, or a room that loaded the
  old row a moment before compaction): `room_unavailable`, the existing retry
  signal.
- Server pushes (`crdt_msg` broadcasts, `crdt_doc_state` replies) carry
  `gen`. A client drops a pushed frame whose `gen` differs from its own. This
  closes the one window the server cannot: a room broadcast that was already
  in a channel mailbox when the room was killed.
- The per-vault fan-out keeps `note_yjs_update` for generation 0 and sends a
  compacted note's bytes as `note_yjs_update_gen` (with `gen`). A released
  plugin ignores an event it does not know, where it would apply
  `note_yjs_update` bytes to its old-lineage doc.
- `crdt_doc_state` with `adopt: true` serves the bytes whatever the client's
  generation: only a client that has just dropped its doc sends it.
- A socket whose frame the fence refused is released from the room at once
  (`fence_room/4`), so it is not pushed the room's later updates. A room that
  will not release yet stays cached marked `fenced` and is pushed nothing.

### What compares against what

The authority is the generation of the doc the bytes meet, never a cache:

| Entry point | Compared against |
|---|---|
| `crdt_msg` (step1, step2, update) | the room's own generation, fixed at bind (read in the same row read as its state) and cached per socket with the room pid |
| `crdt_doc_update` (room-free apply) | checked inside the room fun, atomically with the apply |
| `crdt_doc_state` (read) | the row read that builds the reply |
| `crdt_create` genesis seed | genesis only ever writes a lineage-less row (generation 0 by construction); a genesis checkpoint onto a compacted row fails the checkpoint check below |
| per-vault fan-out (`note_yjs_update`) | the generation read with the state it sends (`CrdtGeneration.fanout/2`): generation 0 keeps the old event, a compacted note uses `note_yjs_update_gen` |
| room tail append (`update_v1`) | `notes.crdt_generation`, in the same statement as the insert (`FOR KEY SHARE` row read). A mismatch inserts nothing and the room exits |
| room checkpoint (timer, unbind, `CheckpointNote`) | the row it unions with; mismatch aborts (`:skipped`) |
| `CrdtDeliver.push_to_live_room` | the room's generation, checked inside the room fun |
| REST, MCP, web REST, link rewriter | plaintext writes: the server encodes them onto the CURRENT row under `PreImageFence` (seq + state nonce). Compaction writes a fresh nonce, so a writer that read the old state misses the fence and retries on the new one. No change needed beyond minting under the generation's server id |
| catch-up pages (`crdt_catchup_since`), manifest | plaintext and hashes only, no Yjs bytes. Unchanged |
| update log replay | compaction only runs on a note with an empty tail (it skips otherwise); an old room's later append fails the generation check above, so the tail only ever holds current-generation rows |

### Server client id per generation

Compaction mints the rebuilt text under the note's server client id **for the
new generation**: `server_client_id(note_id, 0)` is the existing
`phash2({:crdt_note_server, note_id})`, generation g > 0 uses
`phash2({:crdt_note_server, note_id, g})`. Reusing the generation-0 id at
clock 0 would mint ops with the same (client, clock) as ops old-lineage
devices hold; if a fence ever failed, Yjs would silently drop new-lineage ops
as duplicates. A distinct id turns that silent loss into a visible doubling.
Every server write that loads stored state already reads the row, so it gets
the generation from the same row.

## Compaction (one transaction, row locked)

`Engram.Notes.CrdtCompaction.compact(user, note_id)`:

1. Tenant transaction. Lock the row through `PreImageFence.lock/3`
   (`FOR UPDATE`, conflicts with the room append's `FOR KEY SHARE`, so no tail
   append interleaves). Skip unless still over threshold, markdown, live, and
   no archive row exists for the current generation (see retention).
2. Load stored state + tail (`authoritative_doc`'s recipe). `T` = its
   projection.
3. Pick `g' = CrdtGeneration.next(g, now_ms) = max(g + 1, now_ms)` (never `g + 1` alone: a DB restore rolls `g` back, and `g + 1` would reissue a number a device holds for a different lineage). Build the new doc: `server_doc(note_id, g')`, ingest `T` through
   `CrdtBridge.merge_plaintext_into_doc` (the one ingest every write uses).
   Abort unless its projection is byte-identical to `T` (frontmatter that does
   not round-trip, CR handling): telemetry `outcome: :projection_mismatch`.
4. Insert `crdt_lineage_archive(note_id, generation: g, state: old state with
   tail folded in, expires_at: now + 90 d)`, encrypted under the user's DEK
   with AAD bound to `(note_id, g)`.
5. Update the row: new state (fresh nonce, so every pre-image fence on the old
   state misses), `crdt_generation = g'`, `crdt_head = NULL`. Content,
   `content_hash`, `seq` and `version` do not change: the text did not.
6. Delete the note's tail rows.
7. Commit. Then `CrdtRegistry.terminate_rooms([note_id])` (kill without
   checkpoint, forget `DocUpdateDedup`), so any room bound to generation g
   dies. A room started between bind and this kill is also killed: `:global`
   registers the name before bind reads the row.

Crash between any two steps: the transaction rolls back, the row keeps
generation g and its old state, no archive row survives. There is no state
where the row holds the new state under the old generation or the reverse.

### Selection job

`Engram.Workers.CrdtCompact` (Oban, `maintenance` queue, daily at 10:52 UTC
in the off-peak window, its own cron minute):

- Runs only when the `crdt_compaction` flag (flags-only, default OFF) is true
  AND `PluginVersion.effective_minimum()` is at or above
  `CrdtGeneration.min_plugin_version/0`. That constant is `nil` in this PR;
  set it, and raise `PluginVersion.@minimum` to the first plugin release that
  speaks `gen`, in the flag PR. Until then the job logs and does nothing.
- Picks notes with stored state >= 64 KB (`CrdtBloat.alert_min_state_bytes/0`)
  and ratio > 3 over content >= 100 bytes from the narrow size copy on
  `note_index_state` (what the bloat sweep reads once `NoteSizes` is done; no
  decrypt to select; no run before it is filled). Worst first, 100 rows
  scanned, 25 compacted per run, constant work per note. `compact/3`
  re-checks the threshold on the decrypted projection.
- Purges expired lineage archives every run (flag or not).
- Idempotent: a note under threshold, already compacted inside the retention
  window, deleted, or with a live room is skipped and counted.
- Telemetry `[:engram, :crdt, :compaction]` with `state_bytes_before`,
  `state_bytes_after` and `outcome`.

## Client recovery (plugin and SPA)

On `lineage_stale` for note X (or on a step that reveals a higher `gen`):

1. Plugin only: capture disk drift into the old doc first (the existing
   ingest), so an edit on disk is part of the local state.
2. Send `crdt_rebase {doc_id, gen: <local gen>, b64: <full local doc state>}`.
3. Server, `CrdtCompaction.rebase/6`, one tenant transaction with
   `crdt_lineage_archive(X, gen)` locked `FOR UPDATE`.
   - A doc holding ops of a newer generation's server client id is not of
     `gen` (a device that lost its generation record): `lineage_current`,
     nothing merged. The client records the current generation and syncs.
   - Scratch doc = archived state + client bytes. Same lineage, so this is an
     exact Yjs merge: every op the server already had dedupes, only unsynced
     local ops add. `M` = its projection; `T_c` = the archived state's
     projection, which is the text the new generation started from.
   - `M == T_c`: nothing unsynced. Reply `{ok, gen: N, outcome: "unchanged"}`.
   - Else: a three-way write through `Notes.rmw_note/5` (the one locked
     read-modify-write every MCP and REST edit uses). Its rebuild takes the
     current text `T` and returns the three-way merge of base `T_c`, ours `M`
     and theirs `T`, computed with the server's existing Yjs three-way
     (`CrdtBridge.merge_plaintext_relative_to_snapshot`): both sides are
     diffed onto a doc holding `T_c`, and Yjs merges them as concurrent edits.
     The result is written by the normal write path (seq, content, fences,
     `deliver_out` to live rooms), and the merged state is stored back as the
     archive in the same transaction. The archive is therefore "every op of
     this lineage already carried over": a retry, or a second device holding
     the same ops, merges to the archive's own text and is `unchanged`. That
     is what makes the rebase exactly-once. Reply `outcome: "rebased"`.
   - No archive row (older than 90 days, or more than one generation behind):
     `{error, lineage_expired, gen: N}`.
4. Client drops its doc for X (IndexedDB store cleared; the note is not
   tombstoned), records generation N, and adopts the server state through the
   existing `adoptServerLineage` read, which flushes disk.
5. `lineage_expired` with local history whose text differs from the server's:
   the plugin keeps both through the existing conflict copy
   (`keepConflictCopy`) before step 4. Never a silent drop.

The client never merges bytes across generations and never builds a second
merge: the server's Yjs three-way and `rmw_note` are the one write path, and
the plugin reuses its adopt and conflict-copy code.

## Old plugins (requirement 4)

Both, by construction:

1. **Fence.** An old plugin sends no `gen`, so it is generation 0. On a
   compacted note every frame from it is refused before it reaches a doc, and
   nothing of the new generation is sent to it (step1, doc_state and room
   broadcasts all need a matching `gen`). Its edits stay on its disk; it
   cannot corrupt the server or receive bytes that would double its own copy.
   Catch-up still sends it plaintext, which it diffs locally (no lineage).
2. **Floor.** The job refuses to run until the plugin floor is at or above
   the first gen-aware release (above). Every plugin that reports a version
   and is older is refused at socket join (`plugin_upgrade_required`) and
   asked to update, so it cannot even reach the fence. On update it holds
   generation 0 and recovers through `crdt_rebase` like any stale device.

The floor alone is not enough (pre-1.29 mobile sockets do not report a
version, `PluginVersion` "Sockets are only partly closed"), which is why the
fence treats an absent `gen` as 0 instead of trusting the floor.

## Failure modes

| Case | Handling |
|---|---|
| Device offline for weeks with edits made before compaction | Wakes with generation g. First handshake: `lineage_stale`. Rebase merges its state into the archived generation-g state (exact, same lineage), three-way-writes the delta onto the current text. Lands once. Over 90 days: `lineage_expired`, conflict copy, adopt. |
| Two devices, both stale | Each rebases independently. The second one's archived merge already contains whatever the first had synced before compaction, so shared ops dedupe; only its own unsynced ops form its delta. |
| Old plugin | Fenced + floor, above. |
| Write during compaction | REST/MCP: serialized by the row lock and `PreImageFence`; a writer that read the old state retries on the new one. Room appends: serialized by the lock; after commit they fail the generation check, the room dies, the client re-handshakes, gets `lineage_stale`, rebases. Room checkpoint: aborts on generation mismatch. `deliver_out` into an old room: refused inside the room. |
| Crash between state write and generation bump | They are one statement in one transaction. Rolled back together. |
| Crash after commit, before the room kill | The old room keeps running until it dies or appends. Every append fails the generation check (the room exits), every checkpoint aborts, every frame from a client of the new generation mismatches the room. Nothing old reaches the row. |
| A broadcast from the dying old room arrives after the client adopted N | Carries `gen: g`; the client drops it. |
| Compaction run twice | Second run finds the note under threshold, or a live archive row for the note (one compaction per retention window), and skips. |
| DB restored to before a compaction | Generations are clock-floored (`CrdtGeneration.next/2`), so a compaction after the restore never reissues a number a device holds. A client ahead gets `room_unavailable` naming the row's `gen` on `crdt_msg` (`lineage_stale` with the lower gen on `crdt_doc_state`); a pushed frame of a lower gen is reported too. Recovery asks the row (plugin: adopt read; SPA: `crdt_rebase` answers `lineage_current`): equal is a late frame, no-op; lower keeps the local text as a conflict copy and adopts the server's lineage into an empty doc, never merging. Tests: `crdt_compaction_test.exs` "a database restore", plugin and SPA `lineage-generation.test.ts`. |
| Device lost its generation record but kept an adopted doc | It sends generation 0; the rebase finds the newer generation's server client id in its doc and answers `lineage_current`; the client records it and syncs. Never merged into the archive. |

## Tests (TDD, written before the code)

Backend (`test/engram/notes/crdt_compaction_test.exs`,
`test/engram_web/channels/crdt_channel_generation_test.exs`,
`test/engram/workers/crdt_compact_test.exs`):

- (a) a doc with 300 server client ids compacts to < 1.5x its content with
  byte-identical text and `crdt_generation` 1.
- (b) #958 regression: a client doc edited offline before compaction
  rebases after it and the edit appears exactly once (the exact text is
  asserted, so a doubled body fails).
- (c) every entry point refuses an old-generation frame, and an absent `gen`
  on a compacted note: `crdt_msg` step1/update, `crdt_doc_update`,
  `crdt_doc_state`, `CrdtTransport.apply_update`, the checkpoint; and a REST
  write after compaction lands on the new lineage once. The room tail-append
  check and the `push_to_live_room` check need a room bound to the old row
  across a commit, which no harness here drives: covered by review, not by a
  test.
- (d) two devices plus an MCP write across a compaction: final text holds
  each edit once.
- (e) a crash injected between the state write and the commit (an
  `InterleaveHook` raise) leaves the old state and generation 0, no archive.
- (f) the job does nothing while the floor is below the gen-aware version or
  the flag is off, and an absent `gen` is generation 0.

Plugin (`tests/crdt/lineage-generation.test.ts`): `gen` rides every frame;
a pushed frame of another generation is dropped; `lineage_stale` drives
rebase, reset, adopt; an offline edit made before compaction ends in the
adopted doc exactly once (sim against a server model); `lineage_expired`
with diverged history keeps a conflict copy.

SPA (`frontend/src/crdt/lineage-generation.test.ts`, `note-page.test.tsx`):
frames tagged with the doc's generation; a frame of another generation
dropped; the generation stored in the doc's own IndexedDB database; rebase
then reset to an empty doc of the new generation; `lineage_expired` keeps a
conflict copy; `lineage_current` keeps the doc; the editor rebinds after a
reset without closing the doc.

## Rollout

1. Backend PR (this): schema, fences, rebase, job behind the flag (OFF).
   Inert: every note is generation 0 and every client sends nothing or 0.
2. Plugin PR: `gen` on the wire, recovery. Ships in a release.
3. After the plugin release: a backend PR sets
   `CrdtGeneration.@min_plugin_version` to it and raises the plugin floor; an
   engram-infra PR adds `crdt_compaction` to the `service_flags` schema and
   turns it on for staging, shipped with its pre-built revert PR. Staging
   soak.
4. Prod: needs Todd.

Rollback: flag off stops new compactions. Already compacted notes stay
correct (fenced) and need no rollback; the archive keeps the old state for 90
days.

A code rollback is not a flag rollback. Once any note holds generation > 0,
an image that predates generations is unsafe for it: that code ignores
`crdt_generation`, so it sends the new lineage to devices still on the old
one as a plain `note_yjs_update` (the #958 doubling), and (from #2928 on)
its server writes mint under the generation-0 server client id at clock 0, a (client, clock)
range devices on the old lineage already hold, so they drop those ops as
duplicates without a trace. So the first compaction in an environment is a
one-way door for the code: before an image rollback below this release,
count `notes WHERE crdt_generation > 0` and treat a non-zero count as a
blocker that needs its own plan.

## Not done here

- Canvas notes are not compacted (their codec rebuild is not proven
  byte-identical); the job skips non-markdown.
- The index room (`filemeta_v0`) is out of scope.
