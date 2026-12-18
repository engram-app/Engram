defmodule Engram.Attachments.InflateGateTest do
  @moduledoc """
  The per-node v3 read gate (spec 2026-12-16 section 6): 4 slots, round
  robin across users, committed streams before first segments, 8 reads per
  user, a bounded first-segment wait, and nothing held by a process that
  is gone. Each test runs its own gate.
  """
  use ExUnit.Case, async: true

  alias Engram.Attachments.InflateGate, as: Gate
  alias Engram.Test.InflateGateHolders, as: Holders

  # Waits are seen through the gate's `queued` event and slots through
  # latched holders, so nothing here depends on timing: the first-wait cap is
  # an hour unless a test is about the cap itself.
  setup do
    gate = start_supervised!({Gate, name: nil, first_wait_ms: :timer.hours(1)})
    %{gate: gate, queued: Holders.attach_queued()}
  end

  defp holder(gate, user, class, tag), do: Holders.start(gate, user, class, tag)

  test "never more than 4 slots; the fifth waits and runs once one frees",
       %{gate: gate, queued: queued} do
    holders = for n <- 1..4, do: holder(gate, "u#{n}", :first, n)
    for n <- 1..4, do: assert_receive({:got_slot, ^n})

    holder(gate, "u5", :first, 5)
    Holders.assert_queued(queued, gate, "u5", :first)
    refute_received {:got_slot, 5}
    assert %{held: 4, waiting_first: 1} = Gate.stats(gate)

    send(Enum.at(holders, 0), :finish)
    assert_receive {:ran, 1, {:ok, :done}}
    assert_receive {:got_slot, 5}
    assert %{held: 4, waiting_first: 0} = Gate.stats(gate)
  end

  test "slots go round robin across users, not in arrival order",
       %{gate: gate, queued: queued} do
    blockers = for n <- 1..4, do: holder(gate, "busy#{n}", :committed, {:b, n})
    for n <- 1..4, do: assert_receive({:got_slot, {:b, ^n}})

    # User a queues three streams, then user b one.
    for n <- 1..3 do
      holder(gate, "a", :committed, {:a, n})
      Holders.assert_queued(queued, gate, "a", :committed)
    end

    holder(gate, "b", :committed, {:b_user, 1})
    Holders.assert_queued(queued, gate, "b", :committed)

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
       %{gate: gate, queued: queued} do
    [first_blocker | _] = for n <- 1..4, do: holder(gate, "busy#{n}", :committed, {:b, n})
    for n <- 1..4, do: assert_receive({:got_slot, {:b, ^n}})

    holder(gate, "new", :first, :first_seg)
    Holders.assert_queued(queued, gate, "new", :first)
    holder(gate, "old", :committed, :next_seg)
    Holders.assert_queued(queued, gate, "old", :committed)

    send(first_blocker, :finish)
    assert_receive {:got_slot, :next_seg}
    # The grant was made before :next_seg heard of it, so this is final.
    refute_received {:got_slot, :first_seg}
    assert %{held: 4, waiting_first: 1, waiting_committed: 0} = Gate.stats(gate)
  end

  test "a first segment that waits past its cap is read_busy; a committed one waits on",
       %{queued: queued} do
    cap = 50

    gate =
      start_supervised!(
        Supervisor.child_spec({Gate, name: nil, first_wait_ms: cap}, id: :short_cap)
      )

    for n <- 1..4, do: holder(gate, "busy#{n}", :committed, {:b, n})
    for n <- 1..4, do: assert_receive({:got_slot, {:b, ^n}})

    {:ok, t1} = Gate.open(gate, "late")
    started = System.monotonic_time(:millisecond)
    assert {:error, :read_busy} = Gate.run(gate, t1, :first, fn -> flunk("ran") end)
    # A timer never fires early, so this bound cannot flake.
    assert System.monotonic_time(:millisecond) - started >= cap
    assert Gate.stats(gate).waiting_first == 0

    # A committed wait queued before a later first wait outlives that first
    # wait's whole cap: it has no cap of its own.
    holder(gate, "late", :committed, :committed)
    Holders.assert_queued(queued, gate, "late", :committed)
    {:ok, t2} = Gate.open(gate, "later")
    assert {:error, :read_busy} = Gate.run(gate, t2, :first, fn -> flunk("ran") end)
    refute_received {:ran, :committed, _}
    assert %{waiting_committed: 1, waiting_first: 0} = Gate.stats(gate)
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

  test "a process that exits gives back its tickets and its slot",
       %{gate: gate, queued: queued} do
    victim = holder(gate, "victim", :first, :victim)
    assert_receive {:got_slot, :victim}
    for n <- 1..3, do: holder(gate, "busy#{n}", :committed, {:b, n})
    for n <- 1..3, do: assert_receive({:got_slot, {:b, ^n}})

    # A waiter that only gets a slot once the gate has handled the exit.
    holder(gate, "next", :committed, :next)
    Holders.assert_queued(queued, gate, "next", :committed)
    assert %{held: 4, tickets: 5} = Gate.stats(gate)

    Process.unlink(victim)
    Process.exit(victim, :kill)
    assert_receive {:got_slot, :next}
    assert %{held: 4, tickets: 4} = Gate.stats(gate)
    assert %{held: 0, tickets: 0} = Gate.user_stats(gate, "victim")
  end

  test "a closed ticket gets no slot", %{gate: gate} do
    {:ok, ticket} = Gate.open(gate, "u")
    :ok = Gate.close(gate, ticket)
    assert {:error, :read_busy} = Gate.run(gate, ticket, :committed, fn -> flunk("ran") end)
  end
end
