defmodule Engram.Test.Opaque do
  @moduledoc """
  Returns its argument with the type hidden from the compiler.

  A test that deliberately passes a wrong-typed value (to prove a guard
  raises) or asserts on a value the type checker already knows trips
  Elixir's type warnings, which `--warnings-as-errors` turns into a failed
  build. A value round-tripped through the mailbox is `dynamic()`, so the
  call is checked at runtime exactly as a real caller's would be.
  """

  @spec opaque(term()) :: term()
  def opaque(value) do
    ref = make_ref()
    send(self(), {ref, value})

    receive do
      {^ref, v} -> v
    end
  end
end
