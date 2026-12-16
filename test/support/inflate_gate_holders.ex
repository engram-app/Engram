defmodule Engram.Test.InflateGateHolders do
  @moduledoc """
  Latched holders for `Engram.Attachments.InflateGate` tests, with no
  sleeps or timing windows: a holder takes a slot, reports it, and keeps
  it until the test says so; a wait is observed through the gate's
  `queued` telemetry event, never by polling or by waiting a while.

  Every message a holder sends carries the tag the test gave it.
  """
  import ExUnit.Assertions

  alias Engram.Attachments.InflateGate, as: Gate

  @queued [:engram, :attachments, :inflate_gate, :queued]

  @doc """
  Attaches a handler for the gate's `queued` event that forwards it to the
  calling test process; detached when the test exits. Returns the ref that
  `assert_queued/4` matches on.
  """
  def attach_queued do
    ref = :telemetry_test.attach_event_handlers(self(), [@queued])
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  @doc "Waits until `gate` (a pid) has queued a `class` wait for `user`."
  def assert_queued(ref, gate, user, class) when is_pid(gate) do
    assert_receive {@queued, ^ref, _, %{gate: ^gate, user: ^user, class: ^class}}
  end

  @doc """
  Spawns (linked) a process that opens a ticket for `user` on `gate` and
  runs one `class` slot. Inside the slot it sends `{:got_slot, tag}` and
  holds the slot until it is sent `:finish`; then it sends `{:ran, tag,
  result}`, closes its ticket and sends `{:closed, tag}` before exiting.
  """
  def start(gate, user, class, tag) do
    test = self()

    spawn_link(fn ->
      {:ok, ticket} = Gate.open(gate, user)

      result =
        Gate.run(gate, ticket, class, fn ->
          send(test, {:got_slot, tag})

          receive do
            :finish -> :done
          end
        end)

      send(test, {:ran, tag, result})
      :ok = Gate.close(gate, ticket)
      send(test, {:closed, tag})
    end)
  end

  @doc """
  Fills every slot of `gate` with committed holders and returns once each
  holds its slot. Pass the result to `release/1`.
  """
  def fill(gate \\ Gate) do
    ref = make_ref()

    holders =
      for n <- 1..Gate.slots() do
        tag = {ref, n}
        {start(gate, "holder-#{inspect(ref)}-#{n}", :committed, tag), tag}
      end

    for {_pid, tag} <- holders, do: assert_receive({:got_slot, ^tag})
    holders
  end

  @doc "Frees `fill/1`'s slots and returns once every holder closed its ticket."
  def release(holders) do
    for {pid, _tag} <- holders, do: send(pid, :finish)
    for {_pid, tag} <- holders, do: assert_receive({:closed, ^tag})
    :ok
  end
end
