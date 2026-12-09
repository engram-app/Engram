defmodule Engram.DiagMemFormatter do
  @moduledoc false
  # DIAG ONLY (ci/diag-partition-memory, do not merge). Every 2 s prints the
  # BEAM's RSS (VmRSS, includes NIF allocations), :erlang.memory totals and
  # the tests running right now; per test, prints the RSS growth when big.
  use GenServer

  @tick 2_000

  def init(_opts) do
    :timer.send_interval(@tick, :tick)
    {:ok, %{running: %{}, peak: 0}}
  end

  def handle_cast({:test_started, t}, s) do
    {:noreply, put_in(s.running[{t.module, t.name}], rss_mb())}
  end

  def handle_cast({:test_finished, t}, s) do
    {start, running} = Map.pop(s.running, {t.module, t.name})
    now = rss_mb()

    if start && now - start > 200 do
      line("GROW #{now - start}MB rss=#{now} #{inspect(t.module)} #{t.name}")
    end

    {:noreply, %{s | running: running}}
  end

  def handle_cast(_, s), do: {:noreply, s}

  def handle_info(:tick, s) do
    rss = rss_mb()
    m = :erlang.memory()
    mb = fn k -> div(m[k], 1_048_576) end

    if rss > 1_200 or rss > s.peak + 300 do
      names =
        s.running
        |> Map.keys()
        |> Enum.map_join(" | ", fn {mod, n} -> "#{inspect(mod)} #{n}" end)

      line(
        "rss=#{rss} total=#{mb.(:total)} bin=#{mb.(:binary)} proc=#{mb.(:processes)} " <>
          "ets=#{mb.(:ets)} running=[#{names}]"
      )
    end

    {:noreply, %{s | peak: max(s.peak, rss)}}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp line(msg) do
    {_, {h, mi, se}} = :calendar.universal_time()
    p = System.get_env("MIX_TEST_PARTITION", "?")
    t = :io_lib.format("~2..0B:~2..0B:~2..0B", [h, mi, se])
    IO.puts("DIAGMEM p#{p} #{t} #{msg}")
  end

  defp rss_mb do
    case File.read("/proc/self/status") do
      {:ok, s} ->
        case Regex.run(~r/VmRSS:\s+(\d+) kB/, s) do
          [_, kb] -> div(String.to_integer(kb), 1024)
          _ -> 0
        end

      _ ->
        0
    end
  end
end
