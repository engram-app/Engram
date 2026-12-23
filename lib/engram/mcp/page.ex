defmodule Engram.MCP.Page do
  @moduledoc """
  The reply cap every MCP read tool shares, and the cut of a list at it.
  Cursors are `Engram.Pager`'s.

  80,000 bytes is about 20,000 tokens: under Claude Code's default of 25,000
  per tool result and claude.ai's 150,000 characters.
  """

  @max_bytes 80_000

  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The items from `offset` on that fit in the cap by `size`, and the offset
  of the rest (`nil` at the end). At least one item is always taken, so following
  cursors always ends.
  """
  @spec take([item], non_neg_integer(), (item -> non_neg_integer())) ::
          {[item], non_neg_integer() | nil}
        when item: term()
  def take(items, offset, size) do
    rest = Enum.drop(items, offset)

    {taken, _spent} =
      Enum.reduce_while(rest, {[], 0}, fn item, {taken, spent} ->
        spent = spent + size.(item)

        if taken != [] and spent > @max_bytes,
          do: {:halt, {taken, spent}},
          else: {:cont, {[item | taken], spent}}
      end)

    count = length(taken)
    next = if count < length(rest), do: offset + count
    {Enum.reverse(taken), next}
  end
end
