defmodule Engram.Notes.YrsApplyUpdateTest do
  @moduledoc """
  Pins fixes in the yrs engine that runs our CRDT apply path. Prod applies
  and merges updates in y_ex's precompiled NIF, so the yrs version that
  matters is the one y_ex locks, not the one `native/engram_native` uses.

  y_ex 0.13.0 locked yrs 0.28.0. There, `BlockSet::exclude` cut off part of
  an incoming update when the doc already held a range inside it: the blocks
  before the known range were dropped for good, and the doc then encoded a
  block with a wrapped-around (negative) length (y-crdt PR 772, a port of Yjs
  commit ee37f0a). y_ex 0.14.0 locks yrs 0.28.2, which fixes it. The same PR
  fixes a use-after-free in that split (y-crdt issue 763); it is not tested
  here because it only shows under a memory sanitizer.

  Each case applies a smaller update and then a larger one that covers it.
  The doc must end up with the same state as one that got the larger update
  alone: the smaller one is already inside it. The updates are hand-encoded
  v1 bytes of client 1, made of GC structs (the form deleted content takes
  in a merged or garbage-collected update).
  """
  use ExUnit.Case, async: true

  # v1 update: 1 client, then per block an info byte and a varuint length.
  # GC info = 0, Skip info = 10. Trailing 0 = empty delete set.
  # client 1, clock 102: 1 GC clock
  @gc_102_len_1 <<1, 1, 1, 102, 0, 1, 0>>
  # client 1, clock 70: 196 GC clocks (70..266), which covers 102
  @gc_70_len_196 <<1, 1, 1, 70, 0, 0xC4, 0x01, 0>>
  # client 1, clock 150: 10 GC clocks
  @gc_150_len_10 <<1, 1, 1, 0x96, 0x01, 0, 10, 0>>
  # client 1, clock 60: 20 GC clocks (60..80), overlaps the start of 70..266
  @gc_60_len_20 <<1, 1, 1, 60, 0, 20, 0>>
  # client 1, clock 250: 30 GC clocks (250..280), overlaps the end of 70..266
  @gc_250_len_30 <<1, 1, 1, 0xFA, 0x01, 0, 30, 0>>

  defp state_after(updates) do
    doc = Yex.Doc.new()
    for update <- updates, do: assert(:ok = Yex.apply_update(doc, update))
    Yex.encode_state_as_update!(doc)
  end

  test "an update around a range the doc already holds is applied whole" do
    assert state_after([@gc_102_len_1, @gc_70_len_196]) == state_after([@gc_70_len_196])
  end

  test "several known ranges inside one incoming block keep the whole block" do
    assert state_after([@gc_102_len_1, @gc_150_len_10, @gc_70_len_196]) ==
             state_after([@gc_70_len_196])
  end

  test "known ranges past both ends of an incoming update join it" do
    assert state_after([@gc_60_len_20, @gc_250_len_30, @gc_70_len_196]) ==
             state_after([@gc_60_len_20, @gc_70_len_196, @gc_250_len_30])
  end
end
