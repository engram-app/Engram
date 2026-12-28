defmodule Engram.JasonCalls do
  @moduledoc "Whether a function hands its work to Jason instead of the JSON NIF."

  import ExUnit.Assertions

  # Traces one process, so tests running beside this one do not count.
  def calls_jason?(name, fun) do
    task =
      Task.async(fn ->
        receive do
          :go -> fun.()
        end
      end)

    pid = task.pid
    :erlang.trace_pattern({Jason, name, :_}, true, [])
    :erlang.trace(pid, true, [:call])
    send(pid, :go)
    Task.await(task)
    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    :erlang.trace_pattern({Jason, name, :_}, false, [])

    receive do
      {:trace, ^pid, :call, {Jason, ^name, _}} -> true
    after
      0 -> false
    end
  end
end
