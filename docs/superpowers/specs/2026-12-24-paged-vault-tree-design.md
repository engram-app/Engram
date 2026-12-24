# Paged vault tree with a browser copy

Status: approved by Todd 2026-12-24 (pick the design that scales to millions of
users). Replaces `GET /api/vault/tree` for the web app. Nothing here reaches
prod without a typed yes.

## Problem

`GET /api/vault/tree` returns the whole vault. On 2026-12-23 one free vault
(64,194 live folders) importing with the web app open drove a prod web
container to 1,677 of 1,844 MiB and its CPU to the limit, over 61 tree reads.
#3302 and #3306 made each read cheaper and cap new empty folders. The cost
still grows with the vault.

Measured locally, 63,991 synthetic folders shaped like that vault, test build
(debug NIF), no database time:

| Step | ms |
|---|---|
| Decrypt names, one native call each | 280 |
| Paths, counts, lists (Elixir) | 1,500 to 2,050 |
| `place_in` + `combine_folders_payload` | 320 to 430 |
| JSON | 1,020 to 1,270 |

The body is 16.5 MB for 703 KB of names. 7.4 MB of it is `folder_tree`, which
neither the web app nor the plugin reads.

## Goal

- No request does work that grows with the vault. Page size bounds it.
- A click never waits on the network once a folder has arrived.
- Any server answers any page. No tree is held between requests.

Budgets on a 100,000-folder vault (CI checks the memory on a small vault, the
`:bench` test the rest): a page of 500 rows under
50 ms and 2 MB of process heap plus native memory.

Measured 2026-12-24 on a loaded dev box, 100,000 folders, 500 rows a page.
Medians of two runs, and the worst page of both:

| Read | Median | Worst | Heap + native | Body |
|---|---|---|---|---|
| walk | 29 to 30 ms | 97 ms | 0.8 MB | 73 KB |
| changes | 32 to 41 ms | 42 ms | 0.8 MB | 72 KB |
| children | 24 to 28 ms | 55 ms | 0.7 MB | 73 KB |

A page of 1,000 notes peaked at 2.8 MB, which is why a page is 500 rows.

## Server

Three reads. Rows are `{id, parent_id, name}` plus what the tree shows of a
note (timestamps) or an attachment (mime, size, mtime). No paths: the client
builds them.

1. **Page** `GET /vault/tree/page?cursor=`. Folders by `(vault_id, id)`, then
   notes and attachments by `(seq, id)` up to `head`, the vault's `change_seq`
   at the first page (on the `(vault_id, seq, id)` indexes they already have).
   A small vault is one reply.
2. **Children** `GET /vault/tree/children?ids=`. Up to 50 folders, `root` for
   the top level, paged as one list. For first paint and for a click on a
   folder not here yet.
3. **Changes** `GET /vault/tree/changes?since=`. Rows whose seq is past
   `since`, deletions included, in `(seq, id)` order, same page size.

A page is 500 rows (1,000 notes held 2.8 MB). Every reply carries `head`, `next` (null: done),
`version` and `skipped`. Dead rows and folder markers fill their place in a
page and are left out of the reply, so a reply can be short and not be the last.

**The client keeps the `head` of its FIRST reply**, of whichever kind, and asks
for changes since it. A later `head` would lose a row deleted between a children
read and the walk.

**A late children reply is dropped.** One whose `head` is below the seq the
client has applied changes up to was read before them: it could bring a deleted
row back, and no later change would remove it. The client asks again.

An `implied` folder is a row nobody made by hand. It outlives its last file, and
the old tree hides it then, so the client hides it while nothing is in it.

**Consistency without a long snapshot.** The client walks the pages, then asks
for changes since `head`. A row that changed, moved or died mid-walk is in that
answer, so pages may be read minutes apart by different servers.

**Folder rename stays one row.** Children point at the parent by ID, so the
feed carries the folder and nothing under it.

### Database addition

Notes and attachments already take a vault seq on every write. Folder rows do
not: `folders.seq` is written by an uncascaded move only, and creates, deletes,
revives and `explicit` flips leave it alone. Its readers treat a set `seq` with
`notes_cascaded = false` as "moved", so the feed gets its own column:

- `folders.change_seq bigint` (expand, nullable), set by a database trigger on
  insert and on a change of parent, name, `explicit` or live/deleted. Some
  twenty places write folder rows, and the previous release writes them too
  during a deploy. A trigger misses none.
- The value is the seq the writing transaction took, or a new one when it took
  none. A second trigger notes each bump of `vaults.change_seq` in a
  transaction-local setting, so 64,000 folders in one transaction share one seq.
  (Head plus one was tried: it sends the last batch again on every reconnect.)
- Index `(vault_id, change_seq, id)`, built concurrently. Pages use the
  existing unique `(vault_id, id)`.
- NULL means "before the feed", which a client that walked the pages has.

### Rust

One NIF per page: encrypted rows in, finished reply bytes out. It decrypts and
writes the body in one pass, so no per-row map is built after the query. The
crypto is the existing envelope code. A row that will not open is left out,
logged and counted in `skipped`: the old endpoint fails the whole tree for one
bad note, and a walk that cannot pass a row would never end. Dirty scheduler above the size the other envelope calls use.

### Limits

- One background page per vault and a fixed number per node
  (`ConcurrencyGate`). Over it: 429 with `retry-after`, what every other gate
  answers, and the client waits.
- `children` has its own small pool, so a click never queues behind a walk.
- ALL folders of a vault count towards the plan: Free 1,000, Starter 10,000,
  Pro 20,000 (Todd, 2026-12-24), in its own PR. A vault over it keeps what it
  has, so pages must still hold for one of 64,000. Depth is capped at 64.

## Web app

- Store: IndexedDB, one database per vault. Holds rows and the last seq applied. Deleted on sign-out and user change by the wipe that already
  covers note content.
- The store sits under the one tree query every reader already uses, so no
  reader knows which endpoint filled it.
- Open: draw from the store, then ask for changes. No store: ask for the top
  level, draw, then walk the pages in the background.
- During a first walk the part that is here goes to the sidebar alone. Every
  other reader waits for the whole tree. A folder can look emptier than it is
  until the walk ends, so the sidebar says it is loading and offers no delete,
  move or rename until then.
- The copy of last time is shown at once, but nothing takes a name for free by
  it: uploads and "create the linked note" wait until its changes are read.
- The switch is in the vault list and bootstrap replies, which come before the
  tree, so a new browser never builds the whole tree on the server.
- Pages are applied and paths built on the main thread, after pages 1, 2, 4,
  8 and so on. The sidebar already draws only visible rows. A Web Worker is
  added if the 64,000-folder check in a real browser shows stutter.
- Several tabs: one syncs (Web Locks), the others are told.
- Live events carry their seq. A gap, or a burst over one page, becomes one
  changes read after a random delay. The same delay spreads reconnects after a
  deploy.
- Pickers, search, dashboard and link lookups read the store. Until the walk
  ends they say the list is still loading, and never report "not found".
- No IndexedDB (private mode, quota): the same code on a memory store.

## Staying correct

- Rows are never purged (trash purge strips a note and keeps its row), so any
  past `since` works. One past the head, after a database restore, answers
  `reset` and the client walks again.
- A payload version in every reply. A copy an older app version wrote walks
  again. A tab older than the server's version keeps showing its copy and fails
  its reads until it is reloaded, so a new version ships only with the old one
  still served.
- A background walk every 7 days catches any missed row. No server checksum:
  it would read the whole vault.

## Tests

- Property: random writes between pages, then changes, equals a fresh full
  read. Includes moves, deletes, revives and renames.
- Plans on 100,000 folders: every read uses an index and touches at most a
  page. Budget test for time and memory.
- Tenancy: another user's vault is 404, their cursor 400, and their folder IDs
  have no children here.
- Browser: 64,000 folders on a slow connection. Click on a missing folder
  mid-walk, sign-out wipe, two tabs, offline start.

## Rollout

1. Drop `folder_tree` from the old endpoint.
2. `change_seq`, its writers, the three reads, the NIF, the budgets.
3. The web store behind a flag, off. Staging with the 64,000-folder vault.
4. Flag on in prod by share of users (typed yes). Watch reply time, page memory
   and walk count.
5. Remove the old endpoint once no web build reads it (typed yes to release).

Rollback at any step before 5: flag off. The old endpoint is still there.
