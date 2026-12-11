defmodule Engram.Test.MemoryWatch do
  @moduledoc """
  ExUnit formatter that reports how much memory this test BEAM held, so a
  CI partition's peak is a number in its log instead of a guess (#2876).

  Every 2 s it takes `Engram.Native.memory_snapshot/0` (`charged` is the
  container's anon + shmem: what its `--memory` cap kills on; page cache is
  reclaimable and left out). Each time `charged` climbs past the next
  256 MB step above 1 GB it prints one `MEMWATCH` line: the breakdown, the
  tests running then, and the 3 biggest processes with their stack tops.
  Test files compile while other tests run, so a spike with no test frame on
  the biggest process is a compile (see #2885). At the end it prints the
  peaks, which verify.yml copies into the job summary.
  """
  use GenServer

  @tick_ms 2_000
  @first_report 1_024
  @step 256
  @mb 1_048_576

  @impl true
  def init(_opts) do
    {:ok, _} = :timer.send_interval(@tick_ms, :tick)
    {:ok, %{running: %{}, peak_charged: 0, peak_rss: 0, next: @first_report}}
  end

  @impl true
  def handle_cast({:test_started, t}, s),
    do: {:noreply, put_in(s.running[{t.module, t.name}], true)}

  def handle_cast({:test_finished, t}, s),
    do: {:noreply, %{s | running: Map.delete(s.running, {t.module, t.name})}}

  def handle_cast({:suite_finished, _times}, s) do
    s = sample(s)
    hwm = proc_status_mb("VmHWM")

    line(
      "peak charged=#{s.peak_charged}MB rss=#{s.peak_rss}MB vm_hwm=#{hwm || "?"}MB " <>
        "cgroup_peak=#{cgroup_peak_mb() || "?"}MB"
    )

    {:noreply, s}
  end

  def handle_cast(_event, s), do: {:noreply, s}

  @impl true
  def handle_info(:tick, s), do: {:noreply, sample(s)}
  def handle_info(_msg, s), do: {:noreply, s}

  defp sample(s) do
    {m, _} = Engram.Native.memory_snapshot()
    charged = mb(m.charged || m.rss || 0)
    rss = mb(m.rss || 0)
    s = %{s | peak_charged: max(s.peak_charged, charged), peak_rss: max(s.peak_rss, rss)}

    if charged >= s.next do
      report(charged, rss, m, s.running)
      %{s | next: charged + @step}
    else
      s
    end
  end

  defp report(charged, rss, m, running) do
    e = :erlang.memory()

    tests =
      running
      |> Map.keys()
      |> Enum.take(6)
      |> Enum.map_join(" | ", fn {mod, n} -> "#{inspect(mod)} #{n}" end)

    line(
      "charged=#{charged}MB rss=#{rss}MB erlang=#{mb(m.erlang_total)}MB proc=#{mb(e[:processes])}MB " <>
        "bin=#{mb(e[:binary])}MB ets=#{mb(e[:ets])}MB code=#{mb(e[:code])}MB " <>
        "nif=#{mb(m.nif_live || 0)}MB running=[#{tests}]"
    )

    for {pid, bytes} <- top_processes(3) do
      line("  #{mb(bytes)}MB #{describe(pid)}")
    end
  end

  defp top_processes(n) do
    for(pid <- Process.list(), {:memory, b} <- [Process.info(pid, :memory)], do: {pid, b})
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(n)
  end

  defp describe(pid) do
    info = Process.info(pid, [:registered_name, :current_stacktrace, :dictionary]) || []
    name = if info[:registered_name] in [nil, []], do: pid, else: info[:registered_name]
    initial = get_in(info, [:dictionary, :"$initial_call"])

    stack =
      (info[:current_stacktrace] || [])
      |> Enum.take(4)
      |> Enum.map_join(" < ", fn {mod, fun, arity, _} ->
        "#{inspect(mod)}.#{fun}/#{if is_list(arity), do: length(arity), else: arity}"
      end)

    "#{inspect(name)} init=#{inspect(initial)} at #{stack}"
  end

  defp proc_status_mb(key) do
    with {:ok, status} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/#{key}:\s+(\d+) kB/, status),
         do: div(String.to_integer(kb), 1024),
         else: (_ -> nil)
  end

  # memory.peak is the container cgroup's high-water mark, page cache
  # included, so it reads higher than `charged`; only meaningful when the
  # BEAM sits at the root of a private cgroup namespace (the CI container).
  defp cgroup_peak_mb do
    with {:ok, own} <- File.read("/proc/self/cgroup"),
         true <- Engram.Native.own_cgroup_root?(own),
         {:ok, v} <- File.read("/sys/fs/cgroup/memory.peak"),
         {n, _} <- Integer.parse(v),
         do: mb(n),
         else: (_ -> nil)
  end

  defp mb(bytes), do: div(bytes, @mb)

  defp line(msg) do
    IO.puts("MEMWATCH p#{System.get_env("MIX_TEST_PARTITION", "-")} #{msg}")
  end
end
