defmodule Engram.PromEx.WebSocketTest do
  @moduledoc """
  Verifies the WebSocket PromEx plugin puts the socket signals on `/metrics`.
  Emission is covered by `Engram.Telemetry.WebSocketPollerTest` and
  `EngramWeb.MeteredSerializerTest`.
  """
  use ExUnit.Case, async: true

  alias Engram.PromEx.WebSocket, as: Plugin
  alias Engram.Test.PromExMetrics

  defp metrics do
    (List.wrap(PromExMetrics.of(Plugin)) ++
       List.wrap(Plugin.polling_metrics(otp_app: :engram)))
    |> Enum.flat_map(& &1.metrics)
  end

  defp find(name), do: Enum.find(metrics(), &(&1.name == name))

  test "is registered in the PromEx plugin list (else metrics never reach /metrics)" do
    assert Plugin in Engram.PromEx.plugins()
  end

  test "frame rate and bytes are sums over [:engram, :websocket, :frame]" do
    for {name, measurement} <- [
          {[:engram, :prom_ex, :websocket, :frames, :total], :count},
          {[:engram, :prom_ex, :websocket, :frame_bytes, :total], :bytes}
        ] do
      m = find(name)
      assert %Telemetry.Metrics.Sum{} = m, "missing #{inspect(name)}"
      assert m.event_name == [:engram, :websocket, :frame]
      assert m.measurement == measurement
      assert m.tags == [:direction, :kind, :topic_prefix]
    end
  end

  test "live connections and channels are polled gauges" do
    assert %Telemetry.Metrics.LastValue{tags: [:socket]} =
             find([:engram, :prom_ex, :websocket, :connections])

    assert %Telemetry.Metrics.LastValue{tags: [:topic_prefix]} =
             find([:engram, :prom_ex, :websocket, :channels])

    assert %Telemetry.Metrics.Distribution{tags: [:topic_prefix]} =
             find([:engram, :prom_ex, :websocket, :channel_memory, :bytes])
  end

  test "binary and mailbox residency per process type are polled gauges" do
    for {name, measurement} <- [
          {[:engram, :prom_ex, :websocket, :process, :binary_top, :bytes], :top_binary_bytes},
          {[:engram, :prom_ex, :websocket, :process, :binary, :bytes], :binary_bytes},
          {[:engram, :prom_ex, :websocket, :process, :message_queue_top], :top_message_queue_len}
        ] do
      m = find(name)
      assert %Telemetry.Metrics.LastValue{tags: [:process_type]} = m, "missing #{inspect(name)}"
      assert m.event_name == [:engram, :websocket, :process_residency]
      assert m.measurement == measurement
    end

    for {name, measurement} <- [
          {[:engram, :prom_ex, :websocket, :scan, :duration, :microseconds], :duration_us},
          {[:engram, :prom_ex, :websocket, :scan, :processes], :processes}
        ] do
      assert %Telemetry.Metrics.LastValue{tags: [], measurement: ^measurement} = find(name)
    end
  end

  # The struct checks above pass for a metric PromEx never attaches; only a
  # scrape proves the series lands on /metrics.
  test "a poll puts the residency series on the scrape, one per process type" do
    Engram.Telemetry.WebSocketPoller.measure()
    body = Engram.PromEx |> PromEx.get_metrics() |> IO.iodata_to_binary()

    for metric <- ~w(binary_top_bytes binary_bytes message_queue_top),
        type <- ~w(channel connection note_room index_room pacer other) do
      assert body =~ ~s(engram_prom_ex_websocket_process_#{metric}{process_type="#{type}"} ),
             "#{metric} #{type} not on the scrape"
    end

    assert body =~ ~r/^engram_prom_ex_websocket_scan_duration_microseconds \d/m
    assert body =~ ~r/^engram_prom_ex_websocket_scan_processes \d/m
  end

  test "polls every 30s by default (cadence contract)" do
    [polling] = List.wrap(Plugin.polling_metrics(otp_app: :engram))

    assert polling.poll_rate == :timer.seconds(30),
           "WS gauge cadence is a contract: 30s balances spike-visibility against the O(processes) scan"
  end

  test "no per-tenant / unbounded tags" do
    banned = [:user_id, :vault_id, :topic, :event, :ip]

    for m <- metrics(), tag <- m.tags do
      refute tag in banned, "metric #{inspect(m.name)} has banned tag #{inspect(tag)}"
    end
  end
end
