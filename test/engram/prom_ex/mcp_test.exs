defmodule Engram.PromEx.McpTest do
  @moduledoc """
  Verifies the MCP PromEx plugin metric shape.

  The controller wiring is exercised by the existing
  `EngramWeb.McpControllerTest` suite — covering it here would need a
  full ConnCase + auth harness. Plugin-shape test below is the
  registration guard.
  """
  use ExUnit.Case, async: true

  alias Engram.PromEx.Mcp, as: McpPlugin
  alias Engram.Test.PromExMetrics
  alias PromEx.MetricTypes.Event

  describe "event_metrics/1" do
    test "returns Event struct(s) prefixed [:engram, :prom_ex, :mcp]" do
      events = PromExMetrics.of(McpPlugin) |> List.wrap()
      assert Enum.all?(events, &match?(%Event{}, &1))
      metrics = Enum.flat_map(events, & &1.metrics)
      assert Enum.any?(metrics, fn m -> Enum.at(m.name, 2) == :mcp end)
    end

    test "declares distribution + counter on [:engram, :mcp, :tool, :stop]" do
      metrics =
        PromExMetrics.of(McpPlugin) |> List.wrap() |> Enum.flat_map(& &1.metrics)

      target = [:engram, :mcp, :tool, :stop]

      assert Enum.any?(metrics, fn m ->
               match?(%Telemetry.Metrics.Distribution{}, m) and m.event_name == target
             end)

      assert Enum.any?(metrics, fn m ->
               match?(%Telemetry.Metrics.Counter{}, m) and m.event_name == target
             end)
    end

    test "calls are counted by tool, status and error code" do
      metrics =
        PromExMetrics.of(McpPlugin) |> List.wrap() |> Enum.flat_map(& &1.metrics)

      assert [%Telemetry.Metrics.Counter{tags: [:tool, :status, :code]}] =
               Enum.filter(
                 metrics,
                 &(match?(%Telemetry.Metrics.Counter{}, &1) and
                     &1.event_name == [:engram, :mcp, :tool, :stop])
               )
    end

    test "declares a result_bytes distribution" do
      metrics =
        PromExMetrics.of(McpPlugin) |> List.wrap() |> Enum.flat_map(& &1.metrics)

      assert Enum.any?(metrics, fn m ->
               match?(%Telemetry.Metrics.Distribution{}, m) and m.measurement == :result_bytes
             end)
    end

    # The duration histogram had no reader; the outcome counter is what shows
    # parse timeouts.
    test "declares only an outcome counter on section_parse" do
      metrics =
        PromExMetrics.of(McpPlugin) |> List.wrap() |> Enum.flat_map(& &1.metrics)

      target = [:engram, :mcp, :section_parse, :stop]

      assert [%Telemetry.Metrics.Counter{tags: [:outcome]}] =
               Enum.filter(metrics, &(&1.event_name == target))
    end

    test "refused import hosts are counted by reason only, never by host" do
      metrics =
        PromExMetrics.of(McpPlugin) |> List.wrap() |> Enum.flat_map(& &1.metrics)

      assert [%Telemetry.Metrics.Counter{tags: [:reason]}] =
               Enum.filter(
                 metrics,
                 &(&1.event_name == [:engram, :attachments, :import_host_refused])
               )
    end

    test "no per-tenant tags" do
      metrics =
        PromExMetrics.of(McpPlugin) |> List.wrap() |> Enum.flat_map(& &1.metrics)

      banned = [:user_id, :vault_id, :args, :tenant_id]

      for m <- metrics, tag <- m.tags do
        refute tag in banned, "Mcp metric #{inspect(m.name)} has banned tag #{inspect(tag)}"
      end
    end
  end
end
