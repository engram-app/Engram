# Long-lived processes pin note bytes until they collect

_Last verified: 2026-12-12_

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

Bandit connection processes also hibernate after 15 s (Bandit 1.15 passes
`genserver_options: [hibernate_after: 15_000]` to Thousand Island by default;
verified 2026-12-12: a WebSocket connection and a channel idle 16 s were both
in `:gen_server.loop_hibernate/4` holding 0 B), and
collect on their 5th next keepalive request. A request runs inside that
process, so a large reply's binaries stayed pinned up to 15 s after the send
(one 4 MB `read_notes` reply: ~4x the note). `EngramWeb.LargeJson.send/2`
collects right after a reply whose pre-encoded strings add up to 64 KB or
more (a full sweep costs ~0.2 ms; a few-KB note is not worth one)
(`test/engram_web/controllers/mcp_get_notes_memory_test.exs`).

## Busy WebSocket processes never reach the idle hibernate

Hibernate-after-idle only helps a process that goes quiet. A connection or
channel in a first sync or an import gets a frame every few hundred ms, so it
never idles 15 s, and it allocates too little between frames to collect.
Prod, 2026-12-13: binary memory rose ~62 MB over 3 min of 0.5-0.8 MB
`crdt_create` and catch-up frames, then fell in one step.
`EngramWeb.LargeFrame` (the WebSocket counterpart of `LargeJson`) queues a
collection after any frame over 256 KB. Measured with Bandit 1.15 and
Phoenix 1.8.17, 600 KB frames, held 300 ms after:

| Process | Before | After |
|---|---|---|
| Connection (socket transport) | 1.8-2.4 MB | 0 B |
| Channel | 0.6 MB per frame, 2.4 MB after 10 | 0 B (`CrdtChannel`) |
| Connection with `fullsweep_after: 0` instead | 2.4 MB after 3 frames | dropped: no reliable reduction |

One collection costs 5-20 µs against ~15 ms to handle the frame. Frames
under 256 KB still leave a few hundred KB until the next collection.

## Which process holds it, in prod

`Engram.Telemetry.WebSocketPoller` reports every 30 s, per process type
(`channel`, `connection`, `note_room`, `index_room`, `pacer`, `other`):
`engram_prom_ex_websocket_process_binary_top_bytes` (largest single process),
`..._process_binary_bytes` (sum) and `..._process_message_queue_top`; the
scan's own cost is `engram_prom_ex_websocket_scan_duration_microseconds`.
Rooms are typed by the label `Engram.Notes.CrdtRoom.enter/1` sets in `bind/3`.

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
- A WebSocket process that handles a frame over 256 KB collects right after
  it, through `EngramWeb.LargeFrame.collect_after/1` (the serializer covers
  the transport, `CrdtChannel` itself). A new channel that carries note bytes
  needs a `handle_info(:collect_large_frame, _)` clause and its own case there.
  Fastlane broadcasts are NOT covered: `fastlane!/1` runs in the broadcaster
  before Phoenix sends the frame, so a large `sync:` broadcast (full Yjs
  state from `CrdtDeliver`) stays in each receiving connection until it
  collects on its own (see the `EngramWeb.LargeFrame` moduledoc).
- Never cap or reject a user's frames to fix a memory spike: collect instead.
- A controller that sends note text goes through `EngramWeb.LargeJson.send/2`,
  not `json/2`. A string that appears twice in a reply (MCP text block and
  `structuredContent`, `read_notes` with `format: "both"`) is escaped once and shared (`Engram.JsonStrings.Text`).
