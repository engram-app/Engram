defmodule Engram.MCP.NotesPage do
  @moduledoc """
  Where a `get_notes` reply stopped, and where to cut a note too long for one.

  A cursor names a path by its position in the call's `paths` and a byte in
  that note, with a hash of the text it was cut from: an edit between two
  parts is refused instead of joining halves of two versions.
  """

  @type position :: %{
          index: non_neg_integer(),
          offset: non_neg_integer(),
          hash: String.t() | nil
        }

  @spec encode(non_neg_integer(), non_neg_integer(), String.t() | nil) :: String.t()
  def encode(index, offset, hash),
    do: Base.url_encode64("n1:#{index}:#{offset}:#{hash}", padding: false)

  @doc "The position a cursor names in a call of `count` paths; no cursor is the start."
  @spec decode(term(), pos_integer()) :: {:ok, position()} | :error
  def decode(nil, _count), do: {:ok, %{index: 0, offset: 0, hash: nil}}

  def decode(cursor, count) when is_binary(cursor) do
    with {:ok, "n1:" <> rest} <- Base.url_decode64(cursor, padding: false),
         [index, offset, hash] <- String.split(rest, ":"),
         {index, ""} when index in 0..(count - 1)//1 <- Integer.parse(index),
         {offset, ""} when offset >= 0 <- Integer.parse(offset) do
      {:ok, %{index: index, offset: offset, hash: hash}}
    else
      _ -> :error
    end
  end

  def decode(_cursor, _count), do: :error

  @spec hash(String.t()) :: String.t()
  def hash(text),
    do: :sha256 |> :crypto.hash(text) |> binary_part(0, 9) |> Base.url_encode64()

  @doc """
  At most `max` bytes of `text` from `offset`, and where they end. Ends before
  the last heading in the second half, else after the last blank line there,
  else after the last line, else between two characters.
  """
  @spec cut(String.t(), non_neg_integer(), pos_integer()) :: {String.t(), pos_integer()}
  def cut(text, offset, max) do
    left = byte_size(text) - offset

    if left <= max do
      {binary_part(text, offset, left), offset + left}
    else
      window = binary_part(text, offset, max)
      size = last(window, ~r/\n(?=\#{1,6} )/) || last(window, ~r/\n\r?\n/) || last(window, ~r/\n/)
      size = size || char_boundary(text, offset, max)
      {binary_part(text, offset, size), offset + size}
    end
  end

  # The end of the last match past the middle of the window.
  defp last(window, regex) do
    half = div(byte_size(window), 2)

    case Regex.scan(regex, window, return: :index, offset: half) do
      [] ->
        nil

      found ->
        [{at, length}] = List.last(found)
        at + length
    end
  end

  # UTF-8 continuation bytes are 0b10xxxxxx; a character has at most three.
  defp char_boundary(text, offset, size) do
    Enum.find(size..max(size - 3, 1)//-1, size, fn n ->
      Bitwise.band(:binary.at(text, offset + n), 0b11000000) != 0b10000000
    end)
  end
end
