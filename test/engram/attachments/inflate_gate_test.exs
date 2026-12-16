defmodule Engram.Attachments.InflateGateTest do
  @moduledoc """
  The per-node v3 read gate (spec 2026-12-16 section 6): 4 slots, round
  robin across users, committed streams before first segments, 8 reads per
  user, a bounded first-segment wait, and nothing held by a process that
  is gone. Each test runs its own gate.
  """
  use ExUnit.Case, async: true

  alias Engram.Attachments.InflateGate, as: Gate

  setup do
    gate = start_supervised!({Gate, name: nil, first_wait_ms: 200})
    %{gate: gate}
  end

  # A process that opens a ticket for `user` and runs one slot of `class`,
  # reporting when it got the slot and holding it until told to finish.
  defp holder(gate, user, class \\ :first, tag \\ nil) do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, ticket} = Gate.open(gate, user)

        result =
          Gate.run(gate, ticket, class, fn ->
            send(test, {:got_slot, tag || self()})

            receive do
              :finish -> :done
            end
          end)

        send(test, {:ran, tag || self(), result})

        receive do
          :exit -> :ok
        end
      end)

    pid
  end

  defp wait_stats(gate, pred) do
    Enum.reduce_while(1..200, nil, fn _, _ ->
      s = Gate.stats(gate)
      if pred.(s), do: {:halt, s}, else: Process.sleep(5) && {:cont, s}
    end)
  end

  test "never more than 4 slots; the fifth waits and runs once one frees", %{gate: gate} do
    holders = for n <- 1..5, do: holder(gate, "u#{n}", :first, n)

    for n <- 1..4, do: assert_receive({:got_slot, ^n})
    refute_receive {:got_slot, 5}, 50
    assert %{held: 4, waiting_first: 1} = Gate.stats(gate)

    send(Enum.at(holders, 0), :finish)
    assert_receive {:ran, 1, {:ok, :done}}
    assert_receive {:got_slot, 5}
    assert Gate.stats(gate).held == 4
  end

  test "slots go round robin across users, not in arrival order", %{gate: gate} do
    blockers = for n <- 1..4, do: holder(gate, "busy#{n}", :committed, {:b, n})
    for n <- 1..4, do: assert_receive({:got_slot, {:b, ^n}})

    # User a queues three streams, then user b one.
    for n <- 1..3 do
      holder(gate, "a", :committed, {:a, n})
      wait_stats(gate, &(&1.waiting_committed == n))
    end

    holder(gate, "b", :committed, {:b_user, 1})
    wait_stats(gate, &(&1.waiting_committed == 4))

    # One slot at a time: a1, then b (not a2), then a2, a3.
    order =
      for blocker <- blockers do
        send(blocker, :finish)
        assert_receive {:got_slot, tag}
        tag
      end

    assert order == [{:a, 1}, {:b_user, 1}, {:a, 2}, {:a, 3}]
  end

  test "a committed stream's next segment is served before any first segment",
       %{gate: gate} do
    [first_blocker | _] = for n <- 1..4, do: holder(gate, "busy#{n}", :committed, {:b, n})
    for n <- 1..4, do: assert_receive({:got_slot, {:b, ^n}})

    holder(gate, "new", :first, :first_seg)
    wait_stats(gate, &(&1.waiting_first == 1))
    holder(gate, "old", :committed, :next_seg)
    wait_stats(gate, &(&1.waiting_committed == 1))

    send(first_blocker, :finish)
    assert_receive {:got_slot, :next_seg}
    refute_receive {:got_slot, :first_seg}, 50
  end

  test "a first segment that waits past its cap is read_busy; a committed one waits on",
       %{gate: gate} do
    for n <- 1..4, do: holder(gate, "busy#{n}", :committed, {:b, n})
    for n <- 1..4, do: assert_receive({:got_slot, {:b, ^n}})

    {:ok, t1} = Gate.open(gate, "late")
    started = System.monotonic_time(:millisecond)
    assert {:error, :read_busy} = Gate.run(gate, t1, :first, fn -> flunk("ran") end)
    assert System.monotonic_time(:millisecond) - started >= 200
    assert Gate.stats(gate).waiting_first == 0

    holder(gate, "late", :committed, :committed)
    refute_receive {:ran, :committed, _}, 400
    assert Gate.stats(gate).waiting_committed == 1
  end

  test "8 concurrent reads per user; the ninth is read_busy at once, others unaffected",
       %{gate: gate} do
    tickets = for _ <- 1..8, do: elem(Gate.open(gate, "u"), 1)
    assert {:error, :read_busy} = Gate.open(gate, "u")
    assert {:ok, _} = Gate.open(gate, "other")

    :ok = Gate.close(gate, hd(tickets))
    assert {:ok, _} = Gate.open(gate, "u")
  end

  test "the slot is released when the function returns, before the caller's write",
       %{gate: gate} do
    {:ok, ticket} = Gate.open(gate, "u")
    assert {:ok, :plain} = Gate.run(gate, ticket, :first, fn -> :plain end)
    # A stalled reader (this process, now "writing") holds no slot.
    assert %{held: 0, tickets: 1} = Gate.stats(gate)
  end

  test "a raise inside the slot releases it", %{gate: gate} do
    {:ok, ticket} = Gate.open(gate, "u")
    assert_raise RuntimeError, fn -> Gate.run(gate, ticket, :first, fn -> raise "boom" end) end
    assert Gate.stats(gate).held == 0
  end

  test "a process that exits gives back its tickets and its slot", %{gate: gate} do
    pid = holder(gate, "u", :first, :h)
    assert_receive {:got_slot, :h}
    assert %{held: 1, tickets: 1} = Gate.stats(gate)

    Process.unlink(pid)
    Process.exit(pid, :kill)
    assert %{held: 0, tickets: 0} = wait_stats(gate, &(&1.held == 0 and &1.tickets == 0))
  end

  test "a closed ticket gets no slot", %{gate: gate} do
    {:ok, ticket} = Gate.open(gate, "u")
    :ok = Gate.close(gate, ticket)
    assert {:error, :read_busy} = Gate.run(gate, ticket, :committed, fn -> flunk("ran") end)
  end
end
