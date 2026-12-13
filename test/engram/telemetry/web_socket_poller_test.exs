defmodule Engram.Telemetry.WebSocketPollerTest do
  @moduledoc """
  Pins the WebSocket gauge poller wiring.

  The poller is the only hook between live channel processes and the
  Prometheus reporter — without these assertions a future refactor can
  silently regress us back to "we have no idea how many sockets are
  connected" (the failure mode the obs-coverage milestone calls out).
  """

  use ExUnit.Case, async: false

  alias Engram.Telemetry.WebSocketPoller

  setup do
    handler_id = {__MODULE__, :rand.uniform(1_000_000)}
    test_pid = self()

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:engram, :websocket, :count],
          [:engram, :websocket, :connections],
          [:engram, :websocket, :socket_bytes]
        ],
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok
  end

  describe "measure/0 — count gauge" do
    test "emits engram.websocket.count once per topic_prefix" do
      # Spawn two fake channel processes with sync:* labels and one user:*.
      spawn_channel_proc({Phoenix.Channel, EngramWeb.SyncChannel, "sync:1:a"})
      spawn_channel_proc({Phoenix.Channel, EngramWeb.SyncChannel, "sync:2:b"})
      spawn_channel_proc({Phoenix.Channel, EngramWeb.UserChannel, "user:42"})

      WebSocketPoller.measure()

      events = collect_count_events()

      # One event per discovered topic_prefix plus the synthetic :total.
      prefixes = Map.new(events, fn {_, m, meta} -> {meta.topic_prefix, m.count} end)

      assert prefixes["sync"] >= 2
      assert prefixes["user"] >= 1
      assert prefixes["total"] >= prefixes["sync"] + prefixes["user"]
    end

    test "topic_prefix tag is always a string and bounded in cardinality" do
      spawn_channel_proc({Phoenix.Channel, EngramWeb.SyncChannel, "sync:9:z"})
      WebSocketPoller.measure()

      for {_, _, meta} <- collect_count_events() do
        assert is_binary(meta.topic_prefix),
               "topic_prefix must be a string (Prometheus tag), got: #{inspect(meta.topic_prefix)}"
      end
    end

    test "reports 0 for a routed prefix with no live channels (last_value must not freeze)" do
      # A last_value gauge keeps serving its final sample until it gets a new
      # one. Omitting an empty prefix would publish its old count forever.
      WebSocketPoller.measure()

      prefixes =
        Map.new(collect_count_events(), fn {_, m, meta} -> {meta.topic_prefix, m.count} end)

      # No test spawns crdt/device channels, so these are idle.
      assert prefixes["crdt"] == 0
      assert prefixes["device"] == 0
    end
  end

  describe "measure/0 — connection gauge" do
    test "counts socket transport processes by socket, seeding 0 for idle sockets" do
      spawn_channel_proc({Phoenix.Socket, EngramWeb.UserSocket, nil})
      spawn_channel_proc({Phoenix.Socket, EngramWeb.UserSocket, "users_socket:1"})

      WebSocketPoller.measure()

      counts =
        Stream.repeatedly(fn ->
          receive do
            {:telemetry, [:engram, :websocket, :connections], m, meta} -> {meta.socket, m.count}
          after
            100 -> nil
          end
        end)
        |> Enum.take_while(&(&1 != nil))
        |> Map.new()

      assert counts["user"] >= 2
      assert counts["device"] == 0
      # Unmapped sockets (OriginProbeSocket) land in "other", which must also
      # be seeded or it freezes at the last probe's count.
      assert counts["other"] == 0
    end
  end

  describe "measure/0 — per-socket RAM distribution" do
    test "emits one engram.websocket.socket_bytes event per discovered channel" do
      spawn_channel_proc({Phoenix.Channel, EngramWeb.SyncChannel, "sync:1:a"})
      spawn_channel_proc({Phoenix.Channel, EngramWeb.SyncChannel, "sync:2:b"})

      WebSocketPoller.measure()

      events =
        Stream.repeatedly(fn ->
          receive do
            {:telemetry, [:engram, :websocket, :socket_bytes], m, meta} -> {m, meta}
          after
            100 -> nil
          end
        end)
        |> Enum.take_while(&(&1 != nil))

      assert length(events) >= 2,
             "expected one socket_bytes event per channel pid, got #{length(events)}"

      for {m, meta} <- events do
        assert is_integer(m.bytes) and m.bytes > 0,
               "bytes measurement must be a positive integer"

        assert is_binary(meta.topic_prefix),
               "topic_prefix metadata must be a string"
      end
    end

    test "does NOT include per-user or per-vault labels (cardinality guard)" do
      spawn_channel_proc({Phoenix.Channel, EngramWeb.SyncChannel, "sync:1:vault-aaa"})
      WebSocketPoller.measure()

      events =
        Stream.repeatedly(fn ->
          receive do
            {:telemetry, [:engram, :websocket, :socket_bytes], _, meta} -> meta
          after
            100 -> nil
          end
        end)
        |> Enum.take_while(&(&1 != nil))

      for meta <- events do
        refute Map.has_key?(meta, :user_id), "user_id label leaks tenant cardinality"
        refute Map.has_key?(meta, :vault_id), "vault_id label leaks tenant cardinality"
        refute Map.has_key?(meta, :topic), "raw topic label leaks tenant cardinality"
      end
    end
  end

  describe "measure/0 — which process type holds binaries and mail" do
    # 2026-12-13: a prod web task's binary memory rose ~62 MB in 3 min of
    # large crdt frames and nothing said which process held it.
    setup do
      handler_id = {__MODULE__, :residency, make_ref()}
      test_pid = self()

      :ok =
        :telemetry.attach_many(
          handler_id,
          [[:engram, :websocket, :process_residency], [:engram, :websocket, :scan]],
          fn event, m, meta, _ -> send(test_pid, {:telemetry, event, m, meta}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    test "reports top and total referenced binary bytes and the top queue per type" do
      spawn_holder({Phoenix.Socket, EngramWeb.UserSocket, "users_socket:1"}, 3_000_000, 0)
      spawn_holder({Engram.Notes.CrdtRoom, :note}, 2_000_000, 50)
      spawn_holder({Engram.Notes.CrdtRoom, :index}, 1_500_000, 0)
      spawn_holder({Phoenix.Channel, EngramWeb.CrdtChannel, "crdt:1:a"}, 1_200_000, 7)

      WebSocketPoller.measure()
      by_type = residency_events()

      # Every type, every poll: these feed last_value gauges, which would
      # freeze at an old reading for a type that went quiet.
      assert by_type |> Map.keys() |> Enum.sort() ==
               ~w(channel connection index_room note_room other pacer)

      assert by_type["connection"].top_binary_bytes >= 3_000_000
      assert by_type["note_room"].top_binary_bytes >= 2_000_000
      assert by_type["index_room"].top_binary_bytes >= 1_500_000
      assert by_type["channel"].top_binary_bytes >= 1_200_000
      assert by_type["note_room"].top_message_queue_len >= 50
      assert by_type["channel"].top_message_queue_len >= 7

      for {_type, m} <- by_type do
        assert m.binary_bytes >= m.top_binary_bytes
      end
    end

    test "a binary one process references several times counts once" do
      big = :binary.copy(<<7>>, 1_000_000)
      test_pid = self()

      # Each received copy of `big` is its own reference to one binary.
      pid =
        spawn(fn ->
          Process.put(:"$process_label", {Engram.Notes.CrdtRoom, :index})
          kept = for _ <- 1..3, do: receive(do: ({:keep, b} -> b))
          send(test_pid, {:ready, self()})
          receive(do: (:stop -> kept), after: (5_000 -> kept))
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      for _ <- 1..3, do: send(pid, {:keep, big})
      assert_receive {:ready, ^pid}

      {:binary, refs} = Process.info(pid, :binary)
      assert length(refs) >= 3, "the holder must reference the binary several times"

      WebSocketPoller.measure()
      top = residency_events()["index_room"].top_binary_bytes
      assert top >= 1_000_000 and top < 2_000_000
    end

    # `:sensitive` hides the process dictionary from other processes, so a
    # label read through it (`:proc_lib.get_label/1`) is `:undefined` and
    # every such process landed in `other`. The `:label` item still reads it.
    test "classifies processes marked :sensitive by a DEK read" do
      room = spawn_holder({Engram.Notes.CrdtRoom, :note}, 2_000_000, 3, sensitive: true)
      spawn_holder({Engram.Notes.CrdtRoom, :index}, 1_500_000, 0, sensitive: true)

      spawn_holder({Phoenix.Channel, EngramWeb.CrdtChannel, "crdt:1:a"}, 1_200_000, 0,
        sensitive: true
      )

      spawn_holder({Phoenix.Socket, EngramWeb.UserSocket, "users_socket:1"}, 3_000_000, 0,
        sensitive: true
      )

      assert Process.info(room, {:dictionary, :"$process_label"}) ==
               {{:dictionary, :"$process_label"}, :undefined},
             "the holder must hide its dictionary, as a real note room does"

      WebSocketPoller.measure()
      by_type = residency_events()

      assert by_type["note_room"].top_binary_bytes >= 2_000_000
      assert by_type["note_room"].top_message_queue_len >= 3
      assert by_type["index_room"].top_binary_bytes >= 1_500_000
      assert by_type["channel"].top_binary_bytes >= 1_200_000
      assert by_type["connection"].top_binary_bytes >= 3_000_000
      assert WebSocketPoller.process_type(room) == "note_room"
    end

    test "labels are the bounded process type only" do
      spawn_holder({Phoenix.Channel, EngramWeb.SyncChannel, "sync:1:vault-aaa"}, 10_000, 0)
      WebSocketPoller.measure()

      for {_type, meta} <- residency_metadata() do
        assert Map.keys(meta) == [:process_type]
      end
    end

    test "classifies the fan-out pacer by its registered name" do
      pacer = Process.whereis(Engram.Notes.FanoutPacer)
      assert is_pid(pacer), "FanoutPacer must run in test for this check"
      assert WebSocketPoller.process_type(pacer) == "pacer"
      assert WebSocketPoller.process_type(self()) == "other"
    end

    test "reports what the scan cost: its duration and how many processes it read" do
      WebSocketPoller.measure()
      assert_receive {:telemetry, [:engram, :websocket, :scan], m, meta}
      assert meta == %{}
      assert is_integer(m.duration_us) and m.duration_us >= 0
      assert m.processes >= 1
    end
  end

  describe "topic_prefix/1" do
    test "splits a Phoenix-style topic on the first colon" do
      assert "sync" == WebSocketPoller.topic_prefix("sync:1:vault-a")
      assert "user" == WebSocketPoller.topic_prefix("user:42")
    end

    test "returns the whole topic when no colon is present" do
      assert "lobby" == WebSocketPoller.topic_prefix("lobby")
    end

    test "returns 'unknown' for nil / non-binary topics" do
      assert "unknown" == WebSocketPoller.topic_prefix(nil)
      assert "unknown" == WebSocketPoller.topic_prefix(:not_a_string)
    end
  end

  # ----- helpers -----

  # A labelled process referencing a fresh `bytes`-sized off-heap binary,
  # with `mail` messages it never reads.
  defp spawn_holder(label, bytes, mail, opts \\ []) do
    test_pid = self()

    pid =
      spawn(fn ->
        Process.put(:"$process_label", label)
        # What `Engram.Crypto.get_dek/1` does to every process that touches
        # a plaintext DEK: note rooms always, channels and transports often.
        if opts[:sensitive], do: :erlang.process_flag(:sensitive, true)
        held = :binary.copy(<<1>>, bytes)
        send(test_pid, {:ready, self()})

        receive do
          :stop -> held
        after
          5_000 -> held
        end
      end)

    # Killed with the test: a labelled holder that outlives it shows up in
    # another test's counts (a "crdt" channel in the idle-prefix check).
    on_exit(fn -> Process.exit(pid, :kill) end)
    for i <- 1..mail//1, do: send(pid, {:mail, i})

    receive do
      {:ready, ^pid} -> pid
    after
      1_000 -> flunk("holder did not start")
    end
  end

  defp residency_messages do
    Stream.repeatedly(fn ->
      receive do
        {:telemetry, [:engram, :websocket, :process_residency], m, meta} -> {m, meta}
      after
        100 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
  end

  defp residency_events,
    do: Map.new(residency_messages(), fn {m, meta} -> {meta.process_type, m} end)

  defp residency_metadata,
    do: Enum.map(residency_messages(), fn {_m, meta} -> {meta.process_type, meta} end)

  defp spawn_channel_proc(label) do
    test_pid = self()

    pid =
      spawn(fn ->
        Process.put(:"$process_label", label)
        send(test_pid, {:ready, self()})

        receive do
          :stop -> :ok
        after
          5_000 -> :ok
        end
      end)

    receive do
      {:ready, ^pid} -> :ok
    after
      1_000 -> flunk("fake channel proc did not start")
    end

    # No on_exit/1 here — it only works in setup blocks. The 5_000ms
    # receive timeout in the spawned proc bounds cleanup.
    pid
  end

  defp collect_count_events do
    Stream.repeatedly(fn ->
      receive do
        {:telemetry, [:engram, :websocket, :count], _, _} = e -> e
      after
        100 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
    |> Enum.map(fn {:telemetry, e, m, meta} -> {e, m, meta} end)
  end
end
