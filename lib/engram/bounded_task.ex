defmodule Engram.BoundedTask do
  @moduledoc """
  A fire-and-forget supervised task with an in-flight cap per `key`, for
  side work that must never slow or fail the caller (shadow compares).

  `start/3` takes a slot, then starts `fun` under `Engram.TaskSupervisor`;
  the task gives the slot back when it ends. With every slot taken, or no
  task (the supervisor shutting down), the work is dropped and `:busy`
  comes back: it never waits, queues or raises in the caller.
  """

  @doc "Starts `fun` when one of `max_in_flight` slots for `key` is free."
  @spec start(term(), pos_integer(), (-> term())) :: :ok | :busy
  def start(key, max_in_flight, fun) when is_function(fun, 0) do
    slots = slots(key)

    if :atomics.add_get(slots, 1, 1) <= max_in_flight do
      case Task.Supervisor.start_child(Engram.TaskSupervisor, fn ->
             try do
               fun.()
             after
               :atomics.sub(slots, 1, 1)
             end
           end) do
        {:ok, _pid} -> :ok
        _ -> release(slots)
      end
    else
      release(slots)
    end
  catch
    _kind, _reason -> :busy
  end

  @doc "Tasks in flight for `key` right now."
  @spec in_flight(term()) :: non_neg_integer()
  def in_flight(key), do: :atomics.get(slots(key), 1)

  defp release(slots) do
    :atomics.sub(slots, 1, 1)
    :busy
  end

  defp slots(key) do
    case :persistent_term.get({__MODULE__, key}, nil) do
      nil ->
        ref = :atomics.new(1, [])
        :persistent_term.put({__MODULE__, key}, ref)
        ref

      ref ->
        ref
    end
  end
end
