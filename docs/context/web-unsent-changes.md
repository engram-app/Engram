# Context Doc: what the web app does with changes the server did not get

_Last verified: 2026-12-28 (Engram #3226, #3255, #3227)_

## What This Is

Everything the web app still owes the server is one list per user and vault: the
saved op queue (`frontend/src/crdt/op-queue.ts`, IndexedDB `engram-crdt-queue`).
Creates, renames and deletes go through it. Typing does not: it goes straight out as
`crdt_msg`, and Yjs repairs a lost one, **but only for a note that is open**.

So `frontend/src/crdt/unsent-edits.ts` follows every edit to its answer, and puts a
`text` op with `edit: true` in the queue when the server may lack it:

| The edit | Written down |
|---|---|
| typed while the topic is not joined | at once |
| refused, or timed out | at once |
| no answer for 3 s, or the page is hidden | now, sent 10 s after the last answer, withdrawn once all are answered |
| the connection is given up (vault switch) | at once |

The op holds no text. The text is read from the note's local store when the op is
sent, so one op covers any amount of typing.

## Rules

- **A `text` op without `edit` is a note made here.** The note list adds a row for it
  and a 404 on it is not an error (`makesNote`). With `edit` neither is true, or a note
  deleted elsewhere would come back in the list.
- **`edit` is a field, not a new kind.** An earlier version reads an unknown kind as a
  create with an empty path, so a rollback would send those.
- **All of the text is sent, not a diff**, so nothing depends on what the server has.
  Only text over one frame (5 MB) is sent as the difference from `base`.
- **An op that is being sent is never replaced by a newer edit.** It is marked `again`
  and stays. A new op would start without the failures of the old one (no backoff: the
  whole note went out every few seconds while typing), and the answer to the later edit
  would withdraw what the earlier one still owed.
- **A refused account keeps text and notes only this browser has, and drops the rest**
  (`refuse`, #3227): the refusal can end. The create of an unsent note stays, with a
  rename or delete of it (`isUnsent`), also one made while refused. Its caller gets
  `op_saved` and undoes nothing. Changes to notes the server has are refused and rolled
  back, and so is a new note made while refused. Only `account_deleted` drops all.
- **The server gives a refused account no note list** (403), so the cached list must be
  right without a refetch (`restoreTree`, `applyHeldOps`).
- **Loading a stored note is not an edit.** y-indexeddb applies the stored bytes as an
  update; `manager.ts` tells them apart by origin.

## Signing out

The sign-out wipe deletes this list and all local notes. `useSignOut`
(`frontend/src/auth/unsent-check.tsx`) is for every sign-out somebody clicks: it sends
what it can for up to 5 s, then asks, naming the notes of every vault of this user. If
the list cannot be read it asks without names. The dialog lives in `UnsentCheckHost` at
the router root, because the menu it was clicked in can close meanwhile.

A sign-out nobody clicked (session expired or revoked) still wipes without asking. So
does deleting the account.

## Known gaps

- Folder and attachment changes made offline are not in the queue. They are lost on a
  reload, and the sign-out question does not name them.
- Another vault's changes go out only when that vault is opened.
- With one tab online and one offline on the same note, the online tab can finish the
  op while the other still types. The offline tab sends the rest when it reconnects,
  but not if it is closed before that.
