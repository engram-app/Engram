defmodule Engram.PersistentAtomics do
  @moduledoc """
  A node-wide `:atomics` array per key, made on first use and kept in
  `:persistent_term`: lock-free counters and flags with no owning process
  (`Engram.BoundedTask` slots, `Engram.KeywordStore.Tantivy.Breaker`).

  Two first callers racing may each make an array; the last `put` wins and
  the other caller's first update lands on a dropped array. Every user here
  tolerates losing that one early update.
  """

  @doc "The `size`-slot signed array for `key`, made on first use."
  @spec get(term(), pos_integer()) :: :atomics.atomics_ref()
  def get(key, size) do
    case :persistent_term.get({__MODULE__, key}, nil) do
      nil ->
        ref = :atomics.new(size, signed: true)
        :persistent_term.put({__MODULE__, key}, ref)
        ref

      ref ->
        ref
    end
  end
end
