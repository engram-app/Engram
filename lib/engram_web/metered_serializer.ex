defmodule EngramWeb.MeteredSerializer do
  @moduledoc """
  The stock V2 JSON serializer, plus one `[:engram, :websocket, :frame]` event
  per frame. Every channel frame crosses the serializer in one direction or the
  other, so this is the single place message rate and wire bytes can be
  measured without touching each channel.

  Measurements `%{count: n, bytes: b}`; metadata `%{direction, kind, topic_prefix}`:

    * `decode!/2` — `direction: :in`, `kind: :push`, one per client frame.
    * `encode!/1` — `direction: :out`, `kind: :push | :reply`. Called once per
      socket, so `count: 1`.
    * `fastlane!/1` — `direction: :out`, `kind: :broadcast`. Phoenix encodes a
      broadcast ONCE per node and sends the same binary to every local
      subscriber (`Phoenix.Channel.Server.send/4`), so counting calls would
      count broadcasts, not deliveries. `count` is the number of local
      subscribers that receive this encoding instead, and `bytes` is that many
      copies. Subscribers that intercept the event get the raw `Broadcast`,
      push it themselves, and are counted by `encode!/1` as `kind: :push`
      (`kind` is how the frame left, not where it came from). The sender of
      `broadcast_from` is skipped by dispatch; it is the calling process for
      every `broadcast_from!(socket, ...)`, so `self()` is excluded too. The
      count assumes ONE PubSub registry partition, pinned in
      `Engram.Application`.

  `decode!/2` and `encode!/1` also queue a collection after a frame over
  256 KB in the process that handled it (`EngramWeb.LargeFrame`): decode
  runs in the socket transport, encode in the channel or the transport.

  Only V2 is metered. V1 stays in the endpoint's negotiation list for old
  clients; its frames are not counted.

  `topic_prefix` is bounded to the routed prefixes plus `"phoenix"`
  (heartbeats); anything else is `"other"`. Join replies echo whatever topic
  the client asked for, so the raw prefix would let a client mint label values.
  """

  @behaviour Phoenix.Socket.Serializer

  alias EngramWeb.LargeFrame
  alias Phoenix.Socket.{Broadcast, Message}
  alias Phoenix.Socket.V2.JSONSerializer, as: Inner

  @event [:engram, :websocket, :frame]
  @pubsub Engram.PubSub
  @known_prefixes ["phoenix" | Engram.Telemetry.WebSocketPoller.channel_prefixes()]

  @impl true
  def fastlane!(%Broadcast{} = msg), do: fastlane!(msg, __MODULE__)

  @doc "`fastlane!/1` for a serializer that wraps this one: counts its own subscribers."
  def fastlane!(%Broadcast{} = msg, serializer) do
    encoded = Inner.fastlane!(msg)
    recipients = fastlane_recipients(msg, serializer)
    emit(:out, :broadcast, msg.topic, frame_bytes(encoded), recipients)
    encoded
  end

  @impl true
  def encode!(msg) do
    encoded = Inner.encode!(msg)
    kind = if match?(%Message{}, msg), do: :push, else: :reply
    bytes = frame_bytes(encoded)
    emit(:out, kind, msg.topic, bytes, 1)
    LargeFrame.collect_after(bytes)
    encoded
  end

  # A full frame (8 MB) of note-sized maps holds about 592,000 values and keys.
  # Rust decodes it in 70% of the socket's heap cap; Jason needs all of it, so
  # `Engram.Json`'s lower default closed the socket. The worst frame under this
  # limit holds the dirty scheduler for 0.3 to 0.5 s (native-nifs.md), so only
  # the signed-in socket has it, and a smaller frame gets less: real batches
  # carry more than 11 bytes per value.
  @max_values 600_000
  @min_values 20_000
  @bytes_per_value 10

  @impl true
  def decode!(raw, opts) do
    msg = decode_frame(raw, opts)
    bytes = IO.iodata_length(raw)
    emit(:in, :push, msg.topic, bytes, 1)
    LargeFrame.collect_after(bytes)
    msg
  end

  # `Inner`'s own text decode, with our value limit.
  defp decode_frame(raw, opcode: :text) do
    max_values = raw |> IO.iodata_length() |> div(@bytes_per_value)
    max_values = max_values |> max(@min_values) |> min(@max_values)

    [join_ref, ref, topic, event, payload | _] =
      Engram.Json.decode!(raw, max_values: max_values)

    %Message{topic: topic, event: event, payload: payload, ref: ref, join_ref: join_ref}
  end

  defp decode_frame(raw, opts), do: Inner.decode!(raw, opts)

  defp emit(direction, kind, topic, bytes, count) do
    :telemetry.execute(@event, %{count: count, bytes: bytes * count}, %{
      direction: direction,
      kind: kind,
      topic_prefix: bounded_prefix(topic)
    })
  end

  defp bounded_prefix(topic) when is_binary(topic) do
    prefix = topic |> :binary.split(":") |> hd()
    if prefix in @known_prefixes, do: prefix, else: "other"
  end

  defp bounded_prefix(_), do: "other"

  defp frame_bytes({:socket_push, _opcode, data}), do: IO.iodata_length(data)

  # Matches the subscription `Phoenix.Channel.Server` registers on join:
  # `sender: {Phoenix.Channel.Server, {transport_pid, serializer, intercepts}}`,
  # stored by phoenix_pubsub as `[Phoenix.Channel.Server | {...}]` (phoenix
  # >= 1.8.16; before that it was `{:fastlane, pid, serializer, intercepts}`).
  # A Phoenix internal: `metered_serializer_channel_test.exs` pins it.
  #
  # ponytail: a second O(topic subscribers) walk per broadcast, next to
  # PubSub dispatch's own. Fine at our fan-out; count inside dispatch if a
  # topic ever holds thousands of sockets.
  defp fastlane_recipients(%Broadcast{topic: topic, event: event}, serializer) do
    guards = sender_guards(serializer)

    @pubsub
    |> Registry.select([{{topic, :"$2", :"$3"}, guards, [{:element, 3, {:tl, :"$3"}}]}])
    |> Enum.count(&(event not in &1))
  end

  # The value is the improper list `[Phoenix.Channel.Server | {pid, serializer,
  # intercepts}]`. It is taken apart with `hd`/`tl` guards rather than an
  # improper-list match pattern, which dialyzer rejects (improper_list_constr).
  # A guard that hits a non-list just fails, so other subscriptions are skipped.
  defp sender_guards(serializer) do
    meta = {:tl, :"$3"}

    [
      {:"=/=", :"$2", self()},
      {:is_list, :"$3"},
      {:"=:=", {:hd, :"$3"}, Phoenix.Channel.Server},
      {:is_tuple, meta},
      {:"=:=", {:tuple_size, meta}, 3},
      {:"=:=", {:element, 2, meta}, serializer}
    ]
  end
end
