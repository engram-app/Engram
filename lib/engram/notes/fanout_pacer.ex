defmodule Engram.Notes.FanoutPacer do
  @moduledoc """
  Paces the per-vault CRDT fan-out (`note_yjs_update`) so a large-vault genesis
  burst cannot starve a concurrent live-edit frame on the single `sync:` topic
  (engram-app/Engram#1002).

  Both emit sites (`CrdtPersistence.update_v1/4` delta, `CrdtDeliver.fanout_idle/3`
  full-state) call `emit/4` instead of `Broadcast.emit/3`. Classification is by
  per-note recency, done at the CALL SITE via a public ETS table, so a live edit
  enters this GenServer only when its note still has frames queued here:

    * HOT  — the note had a fan-out within `hot_window_ms` (someone is actively
             editing it) → broadcast immediately from the caller, unless the
             note has frames queued (below).
    * COLD — first touch / stale (bulk enrollment) → enqueued and drained per-vault
             at a bounded rate, room-free and never dropped.

  A note's frames always go out in the order they were emitted. A live edit's
  frame holds only its own change, so a device that gets one before the frame it
  builds on opens a room to repair the note (#2286). A HOT frame for a note that
  still has frames queued therefore goes through the pacer too, which sends that
  note's queued frames first and this one right after, ahead of the backlog.

  The `:fanout_hot` ETS table is periodically swept to evict stale entries and
  keep its size bounded.

  ponytail: single pacer process + two ETS tables. Shard by vault (a Registry of
  per-vault pacers) only if fan-out throughput on one node ever measurably
  saturates this process; at current scale one process is ample.
  """
  use GenServer

  alias Engram.Sync.Broadcast

  require Logger

  @table :fanout_hot
  # note_id => frames handed to the pacer and not broadcast yet. No row = none.
  @queued :fanout_queued

  @default_pacing_enabled true
  @default_hot_window_ms 2_000
  @default_drain_batch 20
  @default_drain_interval_ms 100
  @default_sweep_interval_ms 30_000
  @default_queue_warn_depth 2_000

  # Client -----------------------------------------------------------------

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Fan out `event`/`payload` on `topic` for `note_id`, paced when enabled.

  HOT (recent) notes broadcast inline, or right after their own queued frames
  when they have any; COLD notes are enqueued for paced drain.
  When pacing is disabled, always broadcasts inline (test/rollback path).
  """
  @spec emit(String.t(), String.t(), map(), String.t()) :: :ok
  def emit(topic, event, payload, note_id) do
    if test_dropped?(note_id) do
      :ok
    else
      cond do
        not pacing_enabled?() -> Broadcast.emit(topic, event, payload)
        cold?(note_id) -> hand_over(:enqueue, topic, event, payload, note_id)
        queued?(note_id) -> hand_over(:send_after_queued, topic, event, payload, note_id)
        true -> Broadcast.emit(topic, event, payload)
      end
    end

    :ok
  end

  @doc "Test helper: drop all queues and clear the hot table."
  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @doc """
  Test-only: silently drop the next `n` fan-out emits for `note_id`.

  Simulates a lost live broadcast for the e2e seq-gap-heal proof: the client
  misses this op, the NEXT delivered op for the vault carries a later `seq`,
  and the client must detect it is behind and self-heal via
  `crdt_catchup_since`. Armed via the e2e harness `backend_rpc`; a no-op in
  normal operation (an unset `:persistent_term` read on the emit path).
  """
  @spec test_drop_next(String.t(), pos_integer()) :: :ok
  def test_drop_next(note_id, n \\ 1)
      when is_binary(note_id) and is_integer(n) and n > 0 do
    # An :atomics counter, not a bare integer: concurrent emits for the armed
    # note decrement atomically, so exactly n frames drop even under races
    # (review 2026-07-22 finding 4 — a read/put pair could drop n±1).
    ref = :atomics.new(1, signed: true)
    :atomics.put(ref, 1, n)
    :persistent_term.put({__MODULE__, :drop, note_id}, ref)
  end

  defp test_dropped?(note_id) do
    key = {__MODULE__, :drop, note_id}

    case :persistent_term.get(key, nil) do
      nil ->
        false

      ref ->
        left = :atomics.sub_get(ref, 1, 1)

        cond do
          left > 0 ->
            Logger.warning("fanout pacer TEST-DROP note_id=#{note_id} (#{left} more armed)")
            true

          left == 0 ->
            :persistent_term.erase(key)
            Logger.warning("fanout pacer TEST-DROP note_id=#{note_id} (0 more armed)")
            true

          true ->
            # Exhausted by a concurrent emit that will (or did) erase the key.
            false
        end
    end
  end

  # Marks `note_id` seen now and returns whether it was COLD (not seen within the
  # hot window). Benign lookup/insert race across concurrent emits for one note
  # only ever mis-classifies a frame hot-vs-cold, never loses or corrupts it.
  defp cold?(note_id) do
    now = System.monotonic_time(:millisecond)

    cold =
      case :ets.lookup(@table, note_id) do
        [{^note_id, last}] -> now - last >= hot_window_ms()
        [] -> true
      end

    :ets.insert(@table, {note_id, now})
    cold
  end

  defp queued?(note_id), do: :ets.member(@queued, note_id)

  # Counted before the cast, so the note's next frame cannot be sent inline
  # while this one is still in the pacer's mailbox.
  defp hand_over(how, topic, event, payload, note_id) do
    _ = :ets.update_counter(@queued, note_id, 1, {note_id, 0})
    GenServer.cast(__MODULE__, {how, topic, {event, payload, note_id}})
  end

  # Server -----------------------------------------------------------------

  @impl true
  def init(:ok) do
    opts = [:named_table, :public, :set, read_concurrency: true, write_concurrency: true]
    Enum.each([@table, @queued], &:ets.new(&1, opts))

    _ = Process.send_after(self(), :sweep, sweep_interval_ms())
    {:ok, %{queues: %{}, draining: false}}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@queued)
    {:reply, :ok, %{state | queues: %{}, draining: false}}
  end

  # A topic's backlog is `{turns, frames, count}`: a FIFO of note ids, one turn
  # per queued frame, and the frames by note. Taking one note's frames out never
  # reads the others; the turns it leaves behind are skipped when they come up.
  @impl true
  def handle_cast({:enqueue, topic, {_, _, note_id} = frame}, %{queues: queues} = state) do
    {turns, frames, count} = Map.get(queues, topic, {:queue.new(), %{}, 0})
    frames = Map.update(frames, note_id, [frame], &[frame | &1])
    queues = Map.put(queues, topic, {:queue.in(note_id, turns), frames, count + 1})
    {:noreply, ensure_draining(%{state | queues: queues})}
  end

  # The note is being edited now: its queued frames skip the backlog with it.
  # An emptied backlog stays for the next drain tick to remove.
  @impl true
  def handle_cast({:send_after_queued, topic, {_, _, note_id} = frame}, state) do
    queues =
      with {turns, frames, count} <- state.queues[topic],
           {[_ | _] = ours, rest} <- Map.pop(frames, note_id) do
        ours |> Enum.reverse() |> Enum.each(&broadcast(topic, &1))
        Map.put(state.queues, topic, {turns, rest, count - length(ours)})
      else
        _ -> state.queues
      end

    broadcast(topic, frame)
    {:noreply, %{state | queues: queues}}
  end

  @impl true
  def handle_info(:drain, state) do
    queues =
      state.queues
      |> Enum.map(fn {topic, q} -> {topic, drain_topic(topic, q, drain_batch())} end)
      |> Enum.reject(fn {_topic, {_turns, _frames, count}} -> count == 0 end)
      |> Map.new()

    depths = Enum.map(queues, fn {_topic, {_turns, _frames, count}} -> count end)
    total = Enum.sum(depths)
    max_depth = Enum.max([0 | depths])

    :telemetry.execute(
      [:engram, :fanout_pacer, :drain],
      %{queued: total, max_topic_depth: max_depth, topics: map_size(queues)},
      %{}
    )

    if max_depth >= queue_warn_depth() do
      Logger.warning(
        "fanout pacer queue deep max_topic_depth=#{max_depth} total=#{total} topics=#{map_size(queues)}"
      )
    end

    if map_size(queues) > 0 do
      _ = Process.send_after(self(), :drain, drain_interval_ms())
      {:noreply, %{state | queues: queues, draining: true}}
    else
      {:noreply, %{state | queues: %{}, draining: false}}
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = System.monotonic_time(:millisecond) - hot_window_ms()
    # Delete every note whose last-seen time is at/older than the cutoff.
    :ets.select_delete(@table, [{{:_, :"$1"}, [{:"=<", :"$1", cutoff}], [true]}])
    _ = Process.send_after(self(), :sweep, sweep_interval_ms())
    {:noreply, state}
  end

  # Broadcast up to `n` frames on `topic`, oldest first (per-vault FIFO).
  defp drain_topic(topic, {turns, frames, count}, n) when n > 0 and count > 0 do
    {{:value, note_id}, turns} = :queue.out(turns)

    case Map.pop(frames, note_id) do
      # Its frames already went out ahead of the backlog.
      {nil, _} ->
        drain_topic(topic, {turns, frames, count}, n)

      {ours, rest} ->
        {newer, [oldest]} = Enum.split(ours, -1)
        broadcast(topic, oldest)
        frames = if newer == [], do: rest, else: Map.put(rest, note_id, newer)
        drain_topic(topic, {turns, frames, count - 1}, n - 1)
    end
  end

  defp drain_topic(_topic, backlog, _n), do: backlog

  # Counted off only once it is out: until then the note's next frame must
  # still come through here.
  defp broadcast(topic, {event, payload, note_id}) do
    Broadcast.emit(topic, event, payload)
    _ = :ets.update_counter(@queued, note_id, -1, {note_id, 0})
    :ets.select_delete(@queued, [{{note_id, :"$1"}, [{:"=<", :"$1", 0}], [true]}])
  end

  # Arm the drain timer exactly once; subsequent enqueues ride the running loop.
  defp ensure_draining(%{draining: true} = state), do: state

  defp ensure_draining(state) do
    _ = Process.send_after(self(), :drain, drain_interval_ms())
    %{state | draining: true}
  end

  # Config readers (evaluated at call time so tests can put_env) ------------

  defp pacing_enabled?,
    do: Application.get_env(:engram, :fanout_pacing_enabled, @default_pacing_enabled) == true

  defp hot_window_ms, do: pos_env(:fanout_hot_window_ms, @default_hot_window_ms)
  defp drain_batch, do: pos_env(:fanout_drain_batch, @default_drain_batch)
  defp drain_interval_ms, do: pos_env(:fanout_drain_interval_ms, @default_drain_interval_ms)
  defp sweep_interval_ms, do: pos_env(:fanout_sweep_interval_ms, @default_sweep_interval_ms)
  defp queue_warn_depth, do: pos_env(:fanout_queue_warn_depth, @default_queue_warn_depth)

  defp pos_env(key, default) do
    case Application.get_env(:engram, key, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end
end
