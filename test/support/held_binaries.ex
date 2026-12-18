defmodule Engram.Test.HeldBinaries do
  @moduledoc """
  Off-heap (refc) binary bytes that given processes reference, each binary
  counted once by id. Per process, unlike `:erlang.memory(:binary)`, which
  counts every process in the VM and so moves with whatever else a loaded
  runner is doing (#3076).
  """

  @doc """
  Bytes `pids` reference, each binary once. Ids in `skip` are left out
  (memory that already existed, such as a stored object the code slices).
  A dead pid counts 0.
  """
  @spec bytes(pid() | [pid()], MapSet.t()) :: non_neg_integer()
  def bytes(pids, skip \\ MapSet.new())
  def bytes(pid, skip) when is_pid(pid), do: bytes([pid], skip)

  def bytes(pids, skip) when is_list(pids) do
    pids |> Enum.flat_map(&refs/1) |> bytes_of(skip)
  end

  @doc "Ids of the binaries `pid` references (empty when it is dead)."
  @spec ids(pid()) :: MapSet.t()
  def ids(pid), do: MapSet.new(refs(pid), &elem(&1, 0))

  @doc """
  Polls until `pid` holds under `bound` bytes; returns the last reading.
  Raises if `pid` exits, so a dead process never reads as settled.
  """
  @spec settles_below(pid(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def settles_below(pid, bound, deadline_ms) do
    stop = System.monotonic_time(:millisecond) + deadline_ms

    Stream.repeatedly(fn -> live_bytes!(pid) end)
    |> Enum.reduce_while(nil, fn bytes, _ ->
      cond do
        bytes < bound -> {:halt, bytes}
        System.monotonic_time(:millisecond) > stop -> {:halt, bytes}
        true -> Process.sleep(25) && {:cont, bytes}
      end
    end)
  end

  @doc """
  Runs `fun` in its own process, as an Oban job runs, and samples every
  millisecond until it exits the bytes that process and the processes it
  links (its fetch tasks) hold, skipping ids in `:skip`. `Task` carries
  `$callers`, so the SQL sandbox and Mox stubs reach it. The first sample
  is taken before `fun` starts, so a fast `fun` cannot finish unmeasured.

  Returns `{result, peak_bytes}`.
  """
  @spec peak((-> term()), keyword()) :: {term(), non_neg_integer()}
  def peak(fun, opts \\ []) do
    skip = Keyword.get(opts, :skip, MapSet.new())
    parent = self()

    task =
      Task.async(fn ->
        receive do: (:go -> :ok)
        fun.()
      end)

    first = job_bytes(task.pid, parent, skip) || 0
    send(task.pid, :go)
    peak = sample(task.pid, parent, skip, first)
    {Task.await(task, :infinity), peak}
  end

  defp sample(pid, parent, skip, peak) do
    case job_bytes(pid, parent, skip) do
      nil ->
        peak

      bytes ->
        Process.sleep(1)
        sample(pid, parent, skip, max(peak, bytes))
    end
  end

  # nil once `pid` has exited.
  defp job_bytes(pid, parent, skip) do
    case Process.info(pid, :links) do
      nil -> nil
      {:links, links} -> bytes([pid | Enum.filter(links -- [parent], &is_pid/1)], skip)
    end
  end

  defp live_bytes!(pid) do
    case Process.info(pid, :binary) do
      {:binary, bins} -> bytes_of(bins, MapSet.new())
      nil -> raise ArgumentError, "#{inspect(pid)} exited before its binaries settled"
    end
  end

  defp bytes_of(bins, skip) do
    bins
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reject(&MapSet.member?(skip, elem(&1, 0)))
    |> Enum.reduce(0, fn {_id, size, _refc}, acc -> acc + size end)
  end

  defp refs(pid) do
    case Process.info(pid, :binary) do
      {:binary, bins} -> bins
      nil -> []
    end
  end
end
