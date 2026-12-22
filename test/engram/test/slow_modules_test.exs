defmodule Engram.Test.SlowModulesTest do
  use ExUnit.Case, async: true

  alias Engram.Test.SlowModules

  defp finished(module, ms, async), do: %{module: module, time: ms * 1_000, tags: %{async: async}}

  test "totals each module and lists the slowest first" do
    totals =
      [finished(Fast, 100, true), finished(Slow, 900, false), finished(Slow, 700, false)]
      |> Enum.reduce(%{}, &SlowModules.add(&2, &1))

    assert SlowModules.lines(totals) == [
             "SLOWMOD 1.6s 2 tests sync Slow",
             "SLOWMOD 0.1s 1 tests async Fast"
           ]
  end

  test "lists at most 15 modules" do
    totals = for i <- 1..20, into: %{}, do: {:"M#{i}", {i * 1_000_000, 1, true}}
    lines = SlowModules.lines(totals)
    assert length(lines) == 15
    assert hd(lines) =~ "20.0s"
  end

  test "an empty run prints nothing" do
    assert SlowModules.lines(%{}) == []
  end
end
