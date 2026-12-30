# CRDT lineage doubling — why the same edit must be encoded exactly once

_Last verified: 2026-10-21_

**Status:** three distinct mechanisms share this symptom.
1. **Dual-encoder** (server): fixed 2026-07-02 (PR #846). Everything below
   through "Debugging recipe" describes this one.
2. **Flatten boundary** (#958): FIXED 2026-10-21 by REMOVING the checkpoint
   flatten (0.60.1). It never fired in prod (30 days, 53k checkpoints, max
   100-500 client ids) and was a reset, not a merge. See "Second mechanism".
   The safe replacement (2026-12-10) is compaction behind a lineage
   generation fence: `crdt-lineage-generation.md`.
3. **Idempotent write that still mints ops** (plugin frontmatter re-seed):
   fixed in Engram-obsidian#464. See "Third mechanism".

**Symptom class:** stored/live note content duplicates or char-interleaves under
rapid REST writes with a live room: `"Iteration 6"` + `"Iteration 7"` →
`"Iteration 67"`, `"Version 22"`, `"Version 233"`, full-body duplication.
E2E signatures: `test_49_cross_auth_sync` rapid_api_edits timeouts,
`test_78_hash_only_live_update` stale/mangled content, `test_10_rename_propagation`
timeouts. Historic flake #547 (note-live-update) is the same defect leaking through
timer checkpoints.

## The invariant

**One textual change may enter the Yjs universe through exactly one encoder.**
Yjs merges by op identity (client-id + clock), not by text. Two independently
produced op-sets that encode the *same* textual transition (e.g. `delete "1",
insert "2"`) are, to Yjs, two concurrent edits — union keeps both: `"22"`.
There is no server-side way to dedup them after the fact.

Verified minimally (two docs from one ancestor, both ingest the same text,
union the deltas): the text doubles. `Yex`/yrs is not doing anything wrong —
this is CRDT semantics.

## How we violated it (pre-fix architecture)

A REST/MCP write was encoded twice: `Notes.maybe_merge_crdt/4` diffed it onto a fresh doc (fresh
client-id) into `notes.crdt_state`, and `CrdtDeliver.deliver_out` re-diffed the same plaintext onto
the room doc with the room's client-id, which `update_v1` appended to `crdt_update_log`. Once the
REST merge replayed the tail (#846), every write unioned both encodings: deterministic doubling.

## The fix

`CrdtDeliver.push_to_live_room` loads the note's **just-committed CRDT
snapshot** (post-commit read + decrypt) and `Yex.apply_update`s it onto the
room doc. Same lineage as the snapshot ⇒ the room's `update_v1` tail row is a
subset of stored state ⇒ tail replay onto the snapshot is idempotent. Plaintext
`ingest_plaintext` remains only as a degraded fallback when the state cannot be
loaded (missing row / decrypt failure).

Regression test: `crdt_channel_test.exs` "rapid REST writes with a live room".
The key to reproducing in a unit test: `SharedDoc.update_doc` is a **cast** —
you must synchronize on the room text converging AND the tail row landing
before issuing the next REST write, or the race window closes and the test
passes vacuously.

## Remaining single-encoder hazard

A client that seeds its ydoc from disk while the server already has state injects a
foreign-lineage full-text insert. Same doubling, and the server cannot defend. The frontmatter case
of this is the third mechanism below.

## Debugging recipe that cracked it

1. `gh run download <run>` → read the corrupted files in the vault artifacts
   (the interleave pattern itself tells you it's a lineage union, not a lost
   write).
2. Push a TEMP diag commit with `IO.puts` (NOT Logger — RedactFilter scrubs
   content) in `maybe_merge_crdt` (snapshot/tail/incoming texts),
   `CrdtDeliver.push_to_live_room` (room before/after), `update_v1` (bytes +
   doc text), `CrdtCheckpoint.checkpoint` (text), with a targeted run:
   commit message `[e2e: clerk/test_78 or test_49]` runs just those tests.
3. The MERGE-DIAG line `snapshot="…2" tail_doc="…22"` is the smoking gun shape.
4. Revert the diag commit before merge.

## Second mechanism: the flatten boundary (#958, FIXED by removal)

_Added 2026-08-18._

Same symptom, different cause, and the #846 fix does not touch it. Reproduced
against `main` on 2026-08-18:

```
[1] after normal checkpoint:        "ALPHA"
[2] row flattened to fresh lineage; live doc still on old lineage
[3] after post-flatten checkpoint:  "ALPHA BETAALPHA"   <- expected "ALPHA BETA"
```

`maybe_flatten` (`crdt_checkpoint.ex`, removed in 0.60.1) was a RESET, not a
merge: it replaced the doc with a fresh single-client one. The call site
persisted only the flattened `state` and **discarded `_flat_doc`**, so the row
moved to a new lineage while the live room kept running the old one. The next `union_with_row_state` folds two
disjoint lineages, and every old-lineage struct integrates as new content.

This does not violate the one-encoder invariant above. It violates the *other*
assumption the union rests on, stated in `do_checkpoint`'s own comment: "the
stored state is the same lineage deliver_out pushes, so the fold is idempotent."
After a flatten, it is not.

### Why there is no cheap fix (checked, 2026-08-18)

Do not re-derive these. Both obvious directions have holes:

**"Only flatten where it is safe."** There is no such site.

| Caller | Hole |
|---|---|
| `crdt_checkpoint_timer.ex` | live room keeps editing the old lineage |
| `crdt_persistence.ex` (unbind) | watermark prune lets tail rows written *during* the encode survive and replay onto the new lineage at next bind |
| `workers/checkpoint_note.ex` | overflow path from unbind; a room may have re-bound before the job runs |
| `crdt_channel.ex` (genesis) | (no longer applies: genesis now applies the client's own frame and folds row + tail; it mints no server lineage) |

Plus a rebind race with no guard: a client binding a new room mid-unbind loads
the PRE-flatten state, then the unbind commits the flattened one. `snapshot_fence/2`
does not catch it, because a bind is not a write.

**"Detect disjoint lineage (client-id sets) and skip the union."** In 2026-08
this false-positived on genesis, which then seeded a fresh server lineage. As of
2026-10-21 genesis keeps the client's lineage (`apply_detached` →
`fold_row_and_tail` → `seed_against`), so that objection no longer holds; the
Phase 0 objection below still does.

Skipping the union is also not free when detection is right: Phase 0 exists
because a room that missed a `deliver_out` is BEHIND committed writes, and
skipping there re-opens the 2026-07-07 data-loss class (MCP appends erased).

### Resolution (2026-10-21)

The flatten is gone: the checkpoint persists the union state as-is, whatever
its size or client count. A doc past 1,000 client ids keeps a state vector of
about 10 bytes per client, which is cheaper than any lineage-epoch protocol.
Do not reintroduce a server-side reset (new doc + `ingest_plaintext` of the
projection) anywhere: every such site mints a rival lineage. The web
`flattenIfBloated` is being removed for the same reason, and a read-only
rival-lineage detector is being added, both in #2113. Regression test: `crdt_checkpoint_test.exs`, "a big
many-client doc keeps its lineage across checkpoints".

### Recommended direction (superseded by removal)

Record the lineage reset instead of inferring it. A lineage epoch on the row,
bumped on every flatten, lets the union distinguish "the live doc predates this
row's lineage" from "the live doc is merely behind" — the distinction every
proposed fix silently needs and none can currently make. Genesis then declares
its own reset rather than being special-cased at the call site.

Schema + protocol change, so it wants a design pass. The index room does not
flatten (`CrdtIndexPersistence` has no flatten path), so it does not share this
seam today.

### Reproducing it

Shape of the 2026-08 repro: checkpoint a doc normally, then reseed the row state
as a fresh lineage (new doc + `ingest_plaintext(project_doc(doc))`, as
`reseed_stored!` in `crdt_transport_test.exs` does) and write it back, then edit
the ORIGINAL doc and checkpoint again. The committed regression test drives the
real thresholds instead (see "Resolution").

## Third mechanism: an idempotent write that still mints ops

Writing an identical value into a Yjs type still records ops and makes the
writer a NEW client. Plugin `note-seed.ts` `applyFrontmatterInto` replaced the
frontmatter order array unconditionally, so the flush echo of YAML that does not
round-trip (inline arrays, quoted scalars, comments, blank lines in the block)
minted a second lineage on FIRST sync. Fixed in Engram-obsidian#464. Guard at the
op-minting site, not at function entry: a guard at `applyLocalEdit` entry broke
re-sync into a fresh vault (`test_98` went 0/25 to 65/65 doubled).

**Signature:** the stored doc holds exactly two clients, each with a clock equal
to half the character count (`e2e/helpers/lineage_probe.py`). Count clients per
note together with their clocks, not bytes: a first-half == second-half detector
found 17 of 60 when the real count was 224 of 316.

**Diagnosis traps:**
- Opening the note in the web app heals it, so anything a human inspects has
  already converged.
- `content == crdt` proves nothing: `content` is derived from the doc.
- Note count, room count and `genesis_seed` outcomes all look healthy.
- Unit harnesses that never connect a real transport pass against the bug.

**Fences:** e2e `test_100_frontmatter_echo_single_lineage.py` (prefix-scoped
since #1459; see `e2e-session-vault-scoping-trap.md`) and plugin
`tests/crdt/seed-gate.test.ts` "a second device re-seeding the SAME content adds
no client".

## Fourth mechanism: text-match `:stored` on a rival genesis (fixed in PR 2724)

**Symptom:** e2e `test_84_create_race` intermittently left device A's disk
holding the content twice, while the server and device B held it once.

**Mechanism** (plugin `src/sync.ts` at `46b569d0`): (1) a discovery pull writes
the server text under the server id; (2) before `markServerKnown`, `pushFile`
sends `crdt_create` with a fresh genesis; (3) `seed_detached` saw equal text and
replied `:stored` without writing; (4) the plugin applied its rival lineage as if
the server held it, and the server's real update then merged in as a second
insert. A rebuilt-frame lost-ack retry hits the same path.

**Fix:** `seed_detached` folds the frame dry and compares it exactly to the
canonical text. A rival lineage gets `occupied`, which released plugins 1.36 and
1.40 already handle by adopting the server copy. A lineage-less row is claimed by
the first writer through the shared `Engram.Notes.PreImageFence`. Drift returns
409 `crdt_state_drift`. Case A drift (`notes.crdt_state_nonce` set, no body
state) repairs itself on the first fence miss by clearing that exact stale nonce
(`PreImageFence.repair/2`, logged with the note HMAC, counted as
`outcome: repaired_a`); only case B (the nonces differ) still gets the 409.

**Repair and debugging:** nothing self-heals. A doubled disk copy is re-sent on
the next `syncStep1` and spreads, so the only fix is a manual edit. When chasing
this, read the console logs in the e2e artifacts: the plugin's remote logger send
budget dropped the decisive lines.

## A save without `base_hash` over a waiting edit (#3478)

Symptom: the newest edits of a note appear twice right after a whole-note REST
save, e.g. `[[q/n1q/n2]]` after a link rewrite.

Cause: such a save was taken as a change from the stored snapshot, and then
applied to snapshot + update log. Reads serve the log's edits, so the saved text
held them already, and the diff added them again beside the log's own copy.

Now `Engram.Notes.SeenEdits` finds the newest log row it can tell the save
holds, and the save is a change from that row's text. One rule: the saved body is
that text, or every change up to the row lies whole in the start or the end the
two have in common. Waiting text the save does not hold is never deleted.

Not covered (doubled or mixed as before, except the last two):

- edits on both sides of a waiting edit in one save;
- text added inside a waiting passage, or part of that passage removed;
- text put exactly where a waiting row cut some;
- a save that missed more than the newest 7 rows (`@tries`): it counts as
  holding none, so rows it did hold are doubled;
- a waiting deletion can be undone: row 1 adds a line above `- old item`, row 2
  deletes `- old item`, and a save of row 1's text counts as holding row 2, so
  the item comes back;
- a device still typing: the log holds only `- `, a save that never saw it adds
  `- my item`, then the device types `their item`, which ends up with no bullet
  or on the same line.

A save that removed a waiting edit on purpose looks the same as one that never
saw it, so the edit stays. Only `base_hash` settles these; the plugin is to send
it. Do not add text matching here to guess them.

Lengths are compared in whole characters: Cyrillic letters share their first
byte, so a byte compare takes "фо" for the start of a waiting "фа" and splits
the word. The rows' deltas come from the one replay the save does anyway, and
the body is never turned into UTF-16 (`Engram.Native.utf8_offsets/2` maps the
offsets): that took 1 to 20 s on a 4 MB note.
