defmodule Engram.Test.SlowModules do
  @moduledoc """
  ExUnit formatter that prints the slowest test modules of a run as `SLOWMOD`
  lines. `mix test --slowest-modules` implies `--trace`, which runs every test
  serially, so CI cannot use it. ci/bin/exunit-shard copies the lines into the
  job summary.

  With `EXUNIT_FILE_TIMES` set it also prints one `FILETIME` line per test file,
  which `ci/bin/exunit-plan --refresh` turns into the shard plan's timings.
  """
  use GenServer

  @top 15

  @impl true
  def init(_opts), do: {:ok, {%{}, %{}}}

  @impl true
  def handle_cast({:test_finished, test}, {modules, files}) do
    {:noreply, {add(modules, test), add(files, %{test | module: test.tags.file})}}
  end

  def handle_cast({:suite_finished, _times}, {modules, files} = state) do
    modules |> lines() |> Enum.each(&IO.puts/1)
    if System.get_env("EXUNIT_FILE_TIMES"), do: files |> file_lines() |> Enum.each(&IO.puts/1)
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  @doc "Adds one finished test (`time` in microseconds) to its module's total."
  def add(totals, %{module: module, time: time, tags: tags}) do
    Map.update(totals, module, {time, 1, tags[:async]}, fn {total, count, async} ->
      {total + time, count + 1, async}
    end)
  end

  @doc "One line per test file: milliseconds, mode, path from the project root."
  def file_lines(files) do
    for {file, {time, _count, async}} <- Enum.sort(files) do
      "FILETIME #{div(time, 1_000)} #{mode(async)} #{Path.relative_to_cwd(file)}"
    end
  end

  @doc "The report lines, slowest module first."
  def lines(totals) do
    totals
    |> Enum.sort_by(fn {_module, {time, _count, _async}} -> -time end)
    |> Enum.take(@top)
    |> Enum.map(fn {module, {time, count, async}} ->
      "SLOWMOD #{Float.round(time / 1_000_000, 1)}s #{count} tests #{mode(async)} #{inspect(module)}"
    end)
  end

  defp mode(async), do: if(async, do: "async", else: "sync")
end
