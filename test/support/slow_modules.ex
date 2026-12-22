defmodule Engram.Test.SlowModules do
  @moduledoc """
  ExUnit formatter that prints the slowest test modules of a run as `SLOWMOD`
  lines. `mix test --slowest-modules` implies `--trace`, which runs every test
  serially, so CI cannot use it. ci/bin/exunit-shard copies the lines into the
  job summary.
  """
  use GenServer

  @top 15

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_cast({:test_finished, test}, totals), do: {:noreply, add(totals, test)}

  def handle_cast({:suite_finished, _times}, totals) do
    totals |> lines() |> Enum.each(&IO.puts/1)
    {:noreply, totals}
  end

  def handle_cast(_event, totals), do: {:noreply, totals}

  @doc "Adds one finished test (`time` in microseconds) to its module's total."
  def add(totals, %{module: module, time: time, tags: tags}) do
    Map.update(totals, module, {time, 1, tags[:async]}, fn {total, count, async} ->
      {total + time, count + 1, async}
    end)
  end

  @doc "The report lines, slowest module first."
  def lines(totals) do
    totals
    |> Enum.sort_by(fn {_module, {time, _count, _async}} -> -time end)
    |> Enum.take(@top)
    |> Enum.map(fn {module, {time, count, async}} ->
      mode = if async, do: "async", else: "sync"
      "SLOWMOD #{Float.round(time / 1_000_000, 1)}s #{count} tests #{mode} #{inspect(module)}"
    end)
  end
end
