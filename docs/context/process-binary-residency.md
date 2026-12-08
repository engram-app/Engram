# Long-lived processes pin note bytes until they collect

_Last verified: 2026-12-08_

**TL;DR:** Any binary over 64 bytes (a note body, a ciphertext, an encoded Yjs state, a base64
frame) lives off-heap and is freed only when every process that referenced it has garbage
collected. A long-lived process that touches a whole note and then goes quiet runs no
collection, so it keeps those bytes for as long as it lives, even though nothing uses them.
Hibernation (a full collection) is the fix; copy-avoidance alone does not help here.

## Measured (perf/sync-path-copies, 4 MB note)

| Process | Held after the operation, before | After |
|---|---|---|
| Note room (`CrdtDoc`, after bind + handshake) | 4.0 MB, until the room exits (`idle_exit_ms`, 5 min) | released after `hibernate_after` (15 s) |
| Checkpoint timer (after one checkpoint) | 13.3 MB (~3.3x the note) | released at once (`:hibernate` after each tick) |
| `CrdtChannel` (handshake, catch-up, doc_state) | 4-9 MB | unchanged: Phoenix already hibernates channels after 15 s idle |

Bandit connection processes also hibernate after 15 s (Bandit default), and
collect on their 5th next keepalive request. A request runs inside that
process, so a large reply's binaries stayed pinned up to 15 s after the send
(one 4 MB `get_notes` reply: ~4x the note). `EngramWeb.LargeJson.send/2`
collects right after a reply whose pre-encoded strings add up to 64 KB or
more (a full sweep costs ~0.2 ms; a few-KB note is not worth one)
(`test/engram_web/controllers/mcp_get_notes_memory_test.exs`).

## How to measure

```elixir
{:binary, bins} = :erlang.process_info(pid, :binary)
bins |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
```

That is the bytes of off-heap binaries `pid` still references. Poll it after the operation:
a value that never drops while the process is idle is pinned garbage.
`test/engram/notes/sync_path_copies_test.exs` does this for the room and the timer.

## Rules

- A process we own that does whole-note work on a quiet cadence (a timer, a worker loop)
  returns `:hibernate` after that work.
- A process whose loop we do not own (`y_ex` rooms) gets `hibernate_after` at start:
  `Engram.Notes.CrdtRoom.start_opts/0`, used by note and index rooms alike.
- Do not hibernate per keystroke: hibernation is a full collection plus a heap re-grow.
- A controller that sends note text goes through `EngramWeb.LargeJson.send/2`,
  not `json/2`. A string that appears twice in a reply (MCP text block and
  `structuredContent`) is escaped once and shared (`Engram.JsonStrings.Text`).
