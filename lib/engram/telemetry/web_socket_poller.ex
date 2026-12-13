defmodule Engram.Telemetry.WebSocketPoller do
  @moduledoc """
  Periodic poller (driven by `Engram.PromEx.WebSocket`) for the WebSocket-shape
  gauges:

    * `[:engram, :websocket, :connections]` — live socket connections (one
      transport process each), by `socket` (`"user"`, `"device"`, `"other"`;
      `"other"` is mostly the origin-probe smoke socket).

    * `[:engram, :websocket, :count]` — live channel count, partitioned
      by `topic_prefix` (`"sync"`, `"crdt"`, `"user"`, `"device"`, plus the
      synthetic `"total"`). One socket hosts several channels, so this is
      not a connection count.

    * `[:engram, :websocket, :socket_bytes]` — per-channel RAM footprint
      (`:erlang.process_info(pid, :memory)`). Emitted once per pid so the
      Telemetry.Metrics `distribution/2` collector can bucket the
      population. Captures the "users holding open huge subscriptions"
      failure mode.

    * `[:engram, :websocket, :process_residency]`: which kind of process
      holds memory. One event per process type every poll (all six, 0 when
      none), measurements `top_binary_bytes` (the single process of that type
      referencing the most off-heap binary bytes), `binary_bytes` (the sum
      over that type) and `top_message_queue_len` (the longest mailbox of
      that type). Types: `channel`, `connection` (the Bandit connection
      process, which is the Phoenix socket transport), `note_room`,
      `index_room`, `pacer` (`Engram.Notes.FanoutPacer`) and `other`.
      Binaries are counted once per process; one binary several processes
      reference counts in each, so sums over types can exceed the node's
      binary memory. Built for the 2026-12-13 prod spike, where binary
      memory rose ~62 MB during large crdt frames and nothing said who held it.

    * `[:engram, :websocket, :scan]`: what this poll cost, `duration_us` and
      `processes` scanned. The poll reads every process once (label,
      mailbox length, binary references), so its cost is
      O(processes + binary references) every 30 s, on the PromEx poller
      process, never on a request path. Only one process's reference list is
      in memory at a time.

  ## Why scan process labels, not Phoenix.Tracker

  Phoenix Channels server processes tag themselves with
  `Process.put(:"$process_label", {Phoenix.Channel, channel_mod, topic})`
  (see `Phoenix.Channel.Server.handle_info({Phoenix.Channel, ...}, _)`), and
  socket transport processes with `{Phoenix.Socket, handler, id}` (see
  `Phoenix.Socket.__init__/1`).
  This label is the cheapest correct way to enumerate channel pids
  without hooking the internals of `Phoenix.PubSub`'s registry — and it
  works whether or not the project uses `Phoenix.Presence` on every
  channel. Cost is ~one map+filter over `Process.list/0` every poll.

  ## Cardinality discipline

  Per the milestone scope: no per-user or per-vault labels. Only
  `topic_prefix` (bounded by the small set of channel definitions in
  `EngramWeb.UserSocket`), `socket` and `process_type` (the six above) ever
  escape as Prometheus tags.

  Known prefixes and sockets are always emitted, as 0 when idle. These feed
  `last_value` gauges, which serve their last sample forever: omitting an
  empty series would freeze its old count.
  """

  @count_event [:engram, :websocket, :count]
  @connections_event [:engram, :websocket, :connections]
  @bytes_event [:engram, :websocket, :socket_bytes]
  @residency_event [:engram, :websocket, :process_residency]
  @scan_event [:engram, :websocket, :scan]

  @channel_prefixes ~w(sync crdt user device)
  @sockets %{EngramWeb.UserSocket => "user", EngramWeb.DeviceSocket => "device"}
  @process_types ~w(channel connection note_room index_room pacer other)
  # The `process_info` label item (OTP 29), `:undefined` when unset. NOT
  # `{:dictionary, :"$process_label"}` or `:proc_lib.get_label/1`: both read
  # the dictionary, which `:sensitive` hides, and `Engram.Crypto.get_dek/1`
  # marks every process that touches a DEK sensitive (every note room, and
  # channels and transports that read note bytes). They read `:undefined`
  # and were counted as `other`.
  @label_key :label

  @doc """
  Topic prefixes of every routed channel (`EngramWeb.UserSocket`,
  `EngramWeb.DeviceSocket`). The one list of bounded `topic_prefix` values;
  `EngramWeb.MeteredSerializer` builds on it. Add a prefix here when adding a
  channel route.
  """
  @spec channel_prefixes() :: [String.t()]
  def channel_prefixes, do: @channel_prefixes

  @doc """
  Entry point invoked by the `Engram.PromEx.WebSocket` polling group.
  """
  @spec measure() :: :ok
  def measure do
    started = System.monotonic_time(:microsecond)
    pacer = Process.whereis(Engram.Notes.FanoutPacer)

    scanned = for pid <- Process.list(), sampled = sample(pid), do: sampled

    labelled = for {pid, label, _} <- scanned, label != :undefined, do: {pid, label}
    channels = for {pid, {Phoenix.Channel, _, topic}} <- labelled, do: {pid, topic_prefix(topic)}
    sockets = for {_pid, {Phoenix.Socket, handler, _}} <- labelled, do: socket_name(handler)

    channels |> Enum.frequencies_by(&elem(&1, 1)) |> emit_counts()
    sockets |> Enum.frequencies() |> emit_connections()
    Enum.each(channels, fn {pid, prefix} -> emit_socket_bytes(pid, prefix) end)

    scanned
    |> Enum.group_by(fn {pid, label, _} -> type_of(pid, label, pacer) end, &elem(&1, 2))
    |> emit_residency()

    :telemetry.execute(
      @scan_event,
      %{
        duration_us: System.monotonic_time(:microsecond) - started,
        processes: length(scanned)
      },
      %{}
    )

    :ok
  end

  @doc """
  The bounded `process_type` tag for `pid`: one of `#{Enum.join(@process_types, ", ")}`.
  """
  @spec process_type(pid()) :: String.t()
  def process_type(pid) when is_pid(pid),
    do: type_of(pid, label(pid), Process.whereis(Engram.Notes.FanoutPacer))

  @doc """
  Splits a Phoenix topic string on the first `:` and returns the prefix.

  Used for the metric tag and as a label generator for unit tests.
  Bounded cardinality by the channel macro list in
  `EngramWeb.UserSocket`.
  """
  @spec topic_prefix(term()) :: String.t()
  def topic_prefix(topic) when is_binary(topic) do
    case :binary.split(topic, ":") do
      [prefix, _rest] -> prefix
      [whole] -> whole
    end
  end

  def topic_prefix(_), do: "unknown"

  # ----- internals -----

  defp socket_name(handler), do: Map.get(@sockets, handler, "other")

  defp type_of(_pid, {Phoenix.Channel, _, _}, _pacer), do: "channel"
  defp type_of(_pid, {Phoenix.Socket, _, _}, _pacer), do: "connection"
  defp type_of(_pid, {Engram.Notes.CrdtRoom, :note}, _pacer), do: "note_room"
  defp type_of(_pid, {Engram.Notes.CrdtRoom, :index}, _pacer), do: "index_room"
  defp type_of(pacer, _label, pacer), do: "pacer"
  defp type_of(_pid, _label, _pacer), do: "other"

  # {pid, label, {referenced off-heap binary bytes, mailbox length}}, or nil
  # for a process that exited after `Process.list/0` (a normal race). ONE
  # process_info call per process: the label is read in the same call
  # (`label/1` is that same lookup on its own),
  # which keeps this scan at the cost of the label-only scan it replaced.
  # A binary the process references several times (one per received copy)
  # counts once.
  defp sample(pid) do
    case Process.info(pid, [@label_key, :message_queue_len, :binary]) do
      [{@label_key, label}, {:message_queue_len, queue}, {:binary, refs}] ->
        {pid, label, {binary_bytes(refs), queue}}

      nil ->
        nil
    end
  end

  defp label(pid) do
    case Process.info(pid, @label_key) do
      {@label_key, label} -> label
      nil -> :undefined
    end
  end

  defp binary_bytes(refs),
    do: :lists.ukeysort(1, refs) |> Enum.reduce(0, fn {_id, size, _}, sum -> sum + size end)

  defp emit_residency(samples_by_type) do
    for type <- @process_types do
      samples = Map.get(samples_by_type, type, [])
      bytes = Enum.map(samples, &elem(&1, 0))
      queues = Enum.map(samples, &elem(&1, 1))

      :telemetry.execute(
        @residency_event,
        %{
          top_binary_bytes: Enum.max(bytes, fn -> 0 end),
          binary_bytes: Enum.sum(bytes),
          top_message_queue_len: Enum.max(queues, fn -> 0 end)
        },
        %{process_type: type}
      )
    end

    :ok
  end

  defp emit_counts(counts_by_prefix) do
    total = counts_by_prefix |> Map.values() |> Enum.sum()

    @channel_prefixes
    |> Map.new(&{&1, 0})
    |> Map.merge(counts_by_prefix)
    |> Enum.each(fn {prefix, count} ->
      :telemetry.execute(@count_event, %{count: count}, %{topic_prefix: prefix})
    end)

    :telemetry.execute(@count_event, %{count: total}, %{topic_prefix: "total"})
  end

  defp emit_connections(counts_by_socket) do
    ["other" | Map.values(@sockets)]
    |> Map.new(&{&1, 0})
    |> Map.merge(counts_by_socket)
    |> Enum.each(fn {socket, count} ->
      :telemetry.execute(@connections_event, %{count: count}, %{socket: socket})
    end)
  end

  defp emit_socket_bytes(pid, prefix) do
    # nil when the channel exited after the scan; that race is normal.
    case Process.info(pid, :memory) do
      {:memory, bytes} when bytes > 0 ->
        :telemetry.execute(@bytes_event, %{bytes: bytes}, %{topic_prefix: prefix})

      _ ->
        :ok
    end
  end
end
