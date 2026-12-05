defmodule Engram.ProcessPeak do
  @moduledoc """
  Runs a function in a fresh process and reports the most heap that process
  held (young + old heap blocks + heap fragments, in bytes), taken from its
  garbage-collection trace events and from its final state. A request's
  terms, lists and iodata live there; refc binaries do not (they are off
  heap), so they are reported apart as `binary_bytes`: the off-heap binaries
  the process still referenced when `fun` returned.

  `allow` lists the repos whose sandbox connection the fresh process may
  use (the caller owns it).
  """

  @word :erlang.system_info(:wordsize)

  @spec run((-> term()), keyword()) ::
          %{
            result: term(),
            peak_bytes: non_neg_integer(),
            binary_bytes: non_neg_integer(),
            us: non_neg_integer()
          }
  def run(fun, opts \\ []) do
    parent = self()
    ref = make_ref()

    pid =
      spawn(fn ->
        receive do
          {^ref, :go} -> :ok
        end

        t0 = System.monotonic_time(:microsecond)
        result = fun.()
        us = System.monotonic_time(:microsecond) - t0
        {:total_heap_size, words} = Process.info(self(), :total_heap_size)
        {:binary, bins} = Process.info(self(), :binary)
        bin_bytes = bins |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        send(parent, {ref, :done, result, words * @word, bin_bytes, us})
      end)

    for repo <- Keyword.get(opts, :allow, []),
        do: Ecto.Adapters.SQL.Sandbox.allow(repo, parent, pid)

    1 = :erlang.trace(pid, true, [:garbage_collection, {:tracer, parent}])
    send(pid, {ref, :go})

    receive do
      {^ref, :done, result, final, bin_bytes, us} ->
        peak = drain(pid, final)
        %{result: result, peak_bytes: peak, binary_bytes: bin_bytes, us: us}
    after
      60_000 -> raise "ProcessPeak: no answer in 60 s"
    end
  end

  # Every GC start/end event carries the heap sizes at that moment.
  defp drain(pid, peak) do
    receive do
      {:trace, ^pid, _gc_event, info} when is_list(info) ->
        drain(pid, max(peak, heap_bytes(info)))
    after
      50 -> peak
    end
  end

  defp heap_bytes(info) do
    words =
      Keyword.get(info, :heap_block_size, 0) + Keyword.get(info, :old_heap_block_size, 0) +
        Keyword.get(info, :mbuf_size, 0)

    words * @word
  end
end
