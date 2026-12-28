defmodule EngramWeb.MeteredSerializerTest do
  @moduledoc """
  Pins the frame meter on the WebSocket wire. The serializer is the one choke
  point every frame crosses in both directions, so if it stops emitting, the
  dashboard's message rate and throughput panels go quiet without erroring.
  """

  use ExUnit.Case, async: false

  import Engram.JasonCalls, only: [calls_jason?: 2]

  alias EngramWeb.{MeteredSerializer, SmallMessageSerializer}
  alias Phoenix.Socket.{Broadcast, Message, Reply}
  alias Phoenix.Socket.V2.JSONSerializer

  @event [:engram, :websocket, :frame]

  setup do
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        @event,
        fn _, m, meta, _ -> send(test_pid, {:frame, m, meta}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  test "encode!/1 output is byte-identical to the V2 JSON serializer" do
    msg = %Message{topic: "sync:v1", event: "note_changed", payload: %{"a" => 1}, ref: "1"}
    assert MeteredSerializer.encode!(msg) == JSONSerializer.encode!(msg)
  end

  test "encode!/1 of a push counts one outbound push frame with its bytes" do
    msg = %Message{topic: "crdt:n1", event: "crdt_msg", payload: %{"b" => "xyz"}}
    {:socket_push, :text, data} = MeteredSerializer.encode!(msg)

    assert_receive {:frame, %{count: 1, bytes: bytes},
                    %{direction: :out, kind: :push, topic_prefix: "crdt"}}

    assert bytes == IO.iodata_length(data)
  end

  test "encode!/1 of a reply is tagged kind: :reply" do
    reply = %Reply{topic: "phoenix", status: :ok, payload: %{}, ref: "1", join_ref: nil}
    MeteredSerializer.encode!(reply)

    assert_receive {:frame, %{count: 1},
                    %{direction: :out, kind: :reply, topic_prefix: "phoenix"}}
  end

  test "decode!/2 counts one inbound frame with the raw frame size" do
    raw = ~s(["1","2","sync:v1","push",{"x":1}])
    assert %Message{topic: "sync:v1"} = MeteredSerializer.decode!(raw, opcode: :text)

    assert_receive {:frame, %{count: 1, bytes: bytes},
                    %{direction: :in, kind: :push, topic_prefix: "sync"}}

    assert bytes == byte_size(raw)
  end

  test "client-chosen topics outside the routed set collapse to \"other\"" do
    # Join replies echo whatever topic the client asked for, so an unbounded
    # topic must never become a Prometheus label value.
    MeteredSerializer.decode!(~s(["1","2","attacker-#{System.unique_integer()}","phx_join",{}]),
      opcode: :text
    )

    assert_receive {:frame, _, %{topic_prefix: "other"}}
  end

  # Subscriptions below mirror what `Phoenix.Channel.Server` registers on join
  # (phoenix >= 1.8.16). `channels/metered_serializer_channel_test.exs` pins
  # that shape against a real join, so these cannot drift from it silently.
  test "fastlane!/1 counts one frame per local subscriber that receives the encoding" do
    topic = "user:#{System.unique_integer([:positive])}"
    event = "vault_renamed"

    subscribe = fn intercepts ->
      test_pid = self()

      spawn(fn ->
        Phoenix.PubSub.subscribe(Engram.PubSub, topic,
          sender: {Phoenix.Channel.Server, {self(), MeteredSerializer, intercepts}}
        )

        send(test_pid, :subscribed)
        Process.sleep(5_000)
      end)

      assert_receive :subscribed
    end

    subscribe.([])
    subscribe.([])
    # Intercepting subscribers get the raw Broadcast and push it themselves
    # (counted by encode!/1), so they must not count here.
    subscribe.([event])

    msg = %Broadcast{topic: topic, event: event, payload: %{"k" => "v"}}
    {:socket_push, :text, data} = MeteredSerializer.fastlane!(msg)

    assert_receive {:frame, %{count: 2, bytes: bytes},
                    %{direction: :out, kind: :broadcast, topic_prefix: "user"}}

    assert bytes == 2 * IO.iodata_length(data)
  end

  test "fastlane!/1 does not count the sender on broadcast_from" do
    # broadcast_from!(socket, ...) dispatches in the sending channel's own
    # process, and dispatch/3 skips that pid, so it receives nothing.
    topic = "crdt:#{System.unique_integer([:positive])}"
    test_pid = self()

    spawn(fn ->
      Phoenix.PubSub.subscribe(Engram.PubSub, topic,
        sender: {Phoenix.Channel.Server, {self(), MeteredSerializer, []}}
      )

      send(test_pid, :subscribed)
      Process.sleep(5_000)
    end)

    assert_receive :subscribed

    Phoenix.PubSub.subscribe(Engram.PubSub, topic,
      sender: {Phoenix.Channel.Server, {self(), MeteredSerializer, []}}
    )

    MeteredSerializer.fastlane!(%Broadcast{topic: topic, event: "crdt_doc_ready", payload: %{}})

    assert_receive {:frame, %{count: 1}, %{kind: :broadcast}}
  end

  test "Engram.PubSub runs one registry partition (the recipient count assumes it)" do
    # dispatch/3 runs once PER PARTITION, each call re-encoding via fastlane!/1,
    # while the recipient count walks ALL partitions. With pool_size > 1 the
    # broadcast count would multiply by the partitions touched. Raising
    # pool_size means moving the count first.
    assert {{:duplicate, _}, 1, _} = :ets.lookup_element(Engram.PubSub, -2, 2)
  end

  test "decode!/2 gives Rust one value per 10 bytes of the frame, 20,000 at least" do
    message = fn values, pad ->
      list = "[" <> Enum.map_join(1..values, ",", fn _ -> "0" end) <> "]"
      ~s([null,"1","sync:v1","push",{"l":#{list},"pad":"#{String.duplicate("a", pad)}"}])
    end

    for {values, pad, jason?} <- [
          {19_000, 0, false},
          {50_000, 0, true},
          {50_000, 500_000, false},
          {610_000, 7_000_000, true}
        ] do
      raw = message.(values, pad)
      decode = fn -> MeteredSerializer.decode!(raw, opcode: :text) end
      assert decode.() == JSONSerializer.decode!(raw, opcode: :text)
      assert calls_jason?(:decode, decode) == jason?, "#{values} values, #{byte_size(raw)} bytes"
    end
  end

  test "is the v2 serializer on the signed-in socket, with v1 still accepted" do
    assert serializers("/socket") == [
             {Phoenix.Socket.V1.JSONSerializer, "~> 1.0.0"},
             {MeteredSerializer, "~> 2.0.0"}
           ]
  end

  test "every socket that needs no token refuses a large message in both protocols" do
    for {path, _, _} <- EngramWeb.Endpoint.__sockets__(), path != "/socket" do
      assert serializers(path) == [
               {SmallMessageSerializer.V1, "~> 1.0.0"},
               {SmallMessageSerializer, "~> 2.0.0"}
             ],
             path
    end
  end

  describe "SmallMessageSerializer" do
    @v1 ~s({"topic":"device:x","event":"phx_join","payload":{},"ref":"1"})
    @v2 ~s(["1","1","device:x","phx_join",{}])

    test "decodes up to its limit and refuses past it, before any decode" do
      max = SmallMessageSerializer.max_bytes()

      for {module, text} <- [{SmallMessageSerializer, @v2}, {SmallMessageSerializer.V1, @v1}] do
        full = String.pad_trailing(text, max)
        assert %Message{topic: "device:x"} = module.decode!(full, opcode: :text)

        # Not JSON: a decode would raise another error.
        assert_raise ArgumentError, "message too large", fn ->
          module.decode!(String.duplicate("x", max + 1), opcode: :text)
        end
      end
    end

    test "encodes as the serializers it wraps" do
      msg = %Message{topic: "device:x", event: "approved", payload: %{"a" => 1}, ref: "1"}
      assert SmallMessageSerializer.encode!(msg) == JSONSerializer.encode!(msg)

      assert SmallMessageSerializer.V1.encode!(msg) ==
               Phoenix.Socket.V1.JSONSerializer.encode!(msg)
    end

    test "fastlane!/1 counts its own subscribers" do
      topic = "device:#{System.unique_integer([:positive])}"
      test_pid = self()

      for serializer <- [SmallMessageSerializer, SmallMessageSerializer, MeteredSerializer] do
        spawn_link(fn ->
          Phoenix.PubSub.subscribe(Engram.PubSub, topic,
            sender: {Phoenix.Channel.Server, {self(), serializer, []}}
          )

          send(test_pid, :subscribed)
          Process.sleep(5_000)
        end)

        assert_receive :subscribed
      end

      msg = %Broadcast{topic: topic, event: "approved", payload: %{}}
      assert SmallMessageSerializer.fastlane!(msg) == JSONSerializer.fastlane!(msg)
      assert_receive {:frame, %{count: 2}, %{kind: :broadcast, topic_prefix: "device"}}
    end
  end

  defp serializers(path) do
    {^path, _handler, opts} = List.keyfind(EngramWeb.Endpoint.__sockets__(), path, 0)
    Keyword.fetch!(opts[:websocket], :serializer)
  end
end
