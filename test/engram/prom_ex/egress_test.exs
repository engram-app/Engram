defmodule Engram.PromEx.EgressTest do
  @moduledoc """
  The egress plugin puts fleet reply bytes and heavy-account reports on
  `/metrics`, with bounded labels only (never an account id).
  """
  use ExUnit.Case, async: true

  alias Engram.PromEx.Egress, as: Plugin
  alias Engram.Test.PromExMetrics

  defp metrics, do: Plugin |> PromExMetrics.of() |> List.wrap() |> Enum.flat_map(& &1.metrics)
  defp find(name), do: Enum.find(metrics(), &(&1.name == name))

  test "is registered in the PromEx plugin list (else metrics never reach /metrics)" do
    assert Plugin in Engram.PromEx.plugins()
  end

  test "wire and body bytes are sums over [:engram, :egress, :response] by surface" do
    for {name, measurement} <- [
          {[:engram, :prom_ex, :egress, :bytes, :total], :bytes},
          {[:engram, :prom_ex, :egress, :body_bytes, :total], :body_bytes}
        ] do
      assert %Telemetry.Metrics.Sum{} = m = find(name), "missing #{inspect(name)}"
      assert m.event_name == [:engram, :egress, :response]
      assert m.measurement == measurement
      assert m.tags == [:surface]
    end
  end

  test "heavy-account reports are counted by client class only" do
    assert %Telemetry.Metrics.Counter{} =
             m = find([:engram, :prom_ex, :egress, :heavy_accounts, :total])

    assert m.event_name == [:engram, :egress, :heavy_account]
    assert m.tags == [:class]
  end
end
