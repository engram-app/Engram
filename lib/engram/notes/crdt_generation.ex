defmodule Engram.Notes.CrdtGeneration do
  @moduledoc """
  The CRDT lineage generation: which Yjs lineage a note's doc is.

  Yjs merges by op identity, so two lineages that encode the same text union
  into the text twice (#958). A compaction (`Engram.Notes.CrdtCompaction`)
  rebuilds a note's doc as a fresh lineage and bumps `notes.crdt_generation`
  in the same transaction. From then on no byte of the old lineage may meet a
  byte of the new one, in either direction. This module is the rule every
  entry point applies; the spec is
  `docs/superpowers/specs/2026-12-10-crdt-compaction-epoch.md` and the
  context doc `docs/context/crdt-lineage-generation.md`.

  ## The wire

  Every client frame that carries or asks for a note's Yjs bytes may carry
  `"gen"`. **Absent means 0**: every released plugin, every SPA tab from
  before the deploy and every script, and correct for every note until it is
  compacted. Anything else that is not a non-negative integer is refused.

  ## The authority

  A frame is compared with the generation of the doc its bytes would meet,
  never with a cache: a room's own generation (fixed at bind, read in the
  same row read as its state, `room_generation/0`), or the row read that
  builds a reply. A room's generation never changes: a compaction kills
  every room of the note.

  Not called "epoch": `Engram.Notes.DocUpdateDedup` and the file-time code
  already use that word for other things.
  """

  alias Engram.Notes.CrdtRoom

  @key :crdt_generation

  # The first plugin release that sends `gen` and recovers from
  # `lineage_stale` (1.43.0, Engram-obsidian#770). The compaction job refuses
  # to run while this is above the plugin floor (`compaction_allowed?/1`), so
  # `PluginVersion`'s floor was raised to it in the same PR. The job still
  # needs the `crdt_compaction` flag (flags-only, engram-infra).
  @min_plugin_version "1.43.0"

  @type t :: non_neg_integer()

  @doc "The client's generation from a frame payload: absent (or nil) is 0."
  @spec from_payload(map()) :: {:ok, t()} | {:error, :bad_generation}
  def from_payload(payload) when is_map(payload) do
    case Map.get(payload, "gen") do
      nil -> {:ok, 0}
      gen when is_integer(gen) and gen >= 0 -> {:ok, gen}
      _ -> {:error, :bad_generation}
    end
  end

  @doc """
  Compare a client's generation with the generation of the doc its bytes
  would meet. `:ok` when equal. `{:error, {:lineage_stale, current}}` when
  the client is behind: it must rebase (`crdt_rebase`) and reset. A client
  AHEAD of the doc (a room that bound the row a moment before a compaction
  committed, or a database restore) gets `{:error, :room_unavailable}`, the
  existing retry signal: the next attempt meets a fresh room.
  """
  @spec check(t(), t()) :: :ok | {:error, {:lineage_stale, t()} | :room_unavailable}
  def check(gen, gen), do: :ok
  def check(client, current) when client < current, do: {:error, {:lineage_stale, current}}
  def check(_client, _current), do: {:error, :room_unavailable}

  @doc """
  The generation a compaction assigns after `current`: above it and never
  below `floor`, the wall clock in milliseconds unless a caller pins it.

  Never `current + 1` alone: a database restored from a backup taken before
  a compaction rolls `crdt_generation` back, and the next compaction would
  reissue a number a device already holds for a DIFFERENT lineage. The
  device would pass the fence and union the two (#958). A clock-floored
  generation is above every generation issued before the restore.
  """
  @spec next(t(), non_neg_integer()) :: t()
  def next(current, floor) when is_integer(current) and is_integer(floor),
    do: max(current + 1, floor)

  @doc "The wall-clock floor `next/2` uses by default."
  @spec clock_floor() :: non_neg_integer()
  def clock_floor, do: System.os_time(:millisecond)

  @doc """
  The reply to a client AHEAD of the doc its bytes would meet: the existing
  `room_unavailable` retry, plus `gen`. A room bound just before a compaction
  is transient (the retry meets a fresh room); a restored database is not,
  and only a client told the server's generation can tell (it asks the row,
  then adopts). Only a client that sends `gen` is ever ahead.
  """
  @spec ahead_reply(String.t(), t()) :: map()
  def ahead_reply(doc_id, current),
    do: %{reason: "room_unavailable", gen: current, doc_id: doc_id}

  @doc "The reply body a stale client gets on every entry point."
  @spec stale_reply(String.t(), t()) :: map()
  def stale_reply(doc_id, current), do: %{reason: "lineage_stale", gen: current, doc_id: doc_id}

  @doc """
  The per-vault fan-out event and payload for a note's Yjs bytes of
  generation `gen`. Generation 0 keeps `note_yjs_update`, unchanged. A
  compacted note's bytes go out as `note_yjs_update_gen` with `"gen"`: a
  plugin that predates generations ignores an unknown event, where it would
  apply `note_yjs_update` bytes to its old-lineage doc and double its copy.
  """
  @spec fanout(t(), map()) :: {String.t(), map()}
  def fanout(0, payload), do: {"note_yjs_update", payload}

  def fanout(gen, payload) when is_integer(gen) and gen > 0,
    do: {"note_yjs_update_gen", Map.put(payload, "gen", gen)}

  @doc "Record the generation a room's doc was bound at (inside the room)."
  @spec put_room_generation(t()) :: :ok
  def put_room_generation(gen) when is_integer(gen) and gen >= 0 do
    Process.put(@key, gen)
    :ok
  end

  @doc "The generation of the room this process is (0 outside a room)."
  @spec room_generation() :: t()
  def room_generation, do: Process.get(@key, 0)

  @doc """
  The generation `room` was bound at, asked of the room itself (one call per
  room observation, cached by the caller with the pid: it never changes).
  """
  @spec room_generation(pid()) :: {:ok, t()} | {:error, :room_unavailable}
  def room_generation(room) when is_pid(room) do
    case CrdtRoom.run(&CrdtRoom.update_doc(room, &1), fn _doc -> room_generation() end) do
      {:ran, gen} -> {:ok, gen}
      _ -> {:error, :room_unavailable}
    end
  catch
    :exit, _ -> {:error, :room_unavailable}
  end

  @doc """
  Runs `fun` on a room's doc only when the room is generation `gen` (the
  lineage the caller's bytes are), checked in the room atomically with the
  apply: bytes of one lineage folded into a doc of another is the #958
  doubling. `call` is the caller's room push (`CrdtRoom.run/2`).

  Returns `{:applied, fun's value}`, `:lineage_moved` (nothing applied), or
  `call`'s own result when the room did not answer `:ok`.

  `{:applied, _}` means the room also stored the change. A room replies to a
  push BEFORE it runs the change's update handlers (y_ex's worker replies,
  then appends to the tail and broadcasts), so its `:ok` alone does not say
  the append landed: a room whose append is refused on generation (a
  compaction committed after the check above, before the room was killed;
  `CrdtPersistence`) dies there, after answering. A second push is served
  only once those handlers ran, so it answers `:ok` exactly when the room
  survived them, and its failure is returned instead of `{:applied, _}`.
  """
  @spec fenced_apply(((Yex.Doc.t() -> :ok) -> term()), t(), (Yex.Doc.t() -> value)) ::
          {:applied, value} | :lineage_moved | term()
        when value: term()
  def fenced_apply(call, gen, fun) when is_integer(gen) and is_function(fun, 1) do
    fenced = fn doc ->
      if room_generation() == gen, do: {:applied, fun.(doc)}, else: :lineage_moved
    end

    case CrdtRoom.run(call, fenced) do
      {:ran, {:applied, _} = applied} -> settled(call, applied)
      {:ran, reply} -> reply
      other -> other
    end
  end

  defp settled(call, applied) do
    case call.(fn _doc -> :ok end) do
      :ok -> applied
      failed -> failed
    end
  end

  @doc "The first plugin release that speaks `gen`, or nil before it exists."
  @spec min_plugin_version() :: String.t() | nil
  def min_plugin_version,
    do: Application.get_env(:engram, :crdt_gen_min_plugin, @min_plugin_version)

  @doc """
  Whether a compaction may run under plugin floor `floor`: only once every
  plugin the floor admits speaks `gen`. An old plugin is fenced anyway (it
  is generation 0), but the floor makes it update instead of sit refused.
  """
  @spec compaction_allowed?(String.t()) :: boolean()
  def compaction_allowed?(floor) when is_binary(floor) do
    with min when is_binary(min) <- min_plugin_version(),
         {:ok, floor_v} <- Version.parse(floor),
         {:ok, min_v} <- Version.parse(min) do
      Version.compare(floor_v, min_v) != :lt
    else
      _ -> false
    end
  end
end
