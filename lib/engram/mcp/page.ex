defmodule Engram.MCP.Page do
  @moduledoc """
  The reply cap every MCP read tool shares, and the cut of a list at it.
  Cursors are `Engram.Pager`'s.

  Claude Code writes a tool result over 50,000 characters (or 25,000 tokens)
  to a file and shows the model its first 2 KB. 40,000 bytes is about 10,000
  tokens and leaves room for the fields around the text.
  """

  @max_bytes 40_000

  @spec max_bytes() :: 40_000
  def max_bytes, do: @max_bytes

  # Links are extra text, so a read that asks for them gets less note text.
  @max_bytes_with_links 30_000

  @doc "Note text one read may carry when it also sends links."
  @spec max_bytes_with_links() :: 30_000
  def max_bytes_with_links, do: @max_bytes_with_links

  @doc "What a listing row costs: its JSON, and at most as much again as a text row."
  @spec row_bytes(map()) :: pos_integer()
  def row_bytes(row), do: 2 * (byte_size(Engram.Json.encode!(row)) + 1)

  @doc """
  The items from `offset` on that fit in `max` bytes by `size`, and the
  offset of the rest (`nil` at the end). At least one item is always taken, so following
  cursors always ends.
  """
  @spec take([item], non_neg_integer(), (item -> non_neg_integer()), integer()) ::
          {[item], non_neg_integer() | nil}
        when item: term()
  def take(items, offset, size, max \\ @max_bytes) do
    rest = Enum.drop(items, offset)

    {taken, _spent} =
      Enum.reduce_while(rest, {[], 0}, fn item, {taken, spent} ->
        spent = spent + size.(item)

        if taken != [] and spent > max,
          do: {:halt, {taken, spent}},
          else: {:cont, {[item | taken], spent}}
      end)

    count = length(taken)
    next = if count < length(rest), do: offset + count
    {Enum.reverse(taken), next}
  end
end
