defmodule Engram.MCP.NotesPage do
  @moduledoc """
  Where a `get_notes` reply stopped, and where to cut a note too long for one.

  Its cursor (`Engram.Pager`) names a path by its position in the call's
  `paths` and a byte in that note, with a hash of the text it was cut from: an
  edit between two parts is refused instead of joining halves of two versions.
  """

  @spec hash(String.t()) :: String.t()
  def hash(text),
    do: :sha256 |> :crypto.hash(text) |> binary_part(0, 9) |> Base.url_encode64()

  @doc """
  At most `max` bytes of `text` from `offset`, and where they end. Ends before
  the last heading in the second half, else after the last blank line there,
  else after the last line, else between two characters.
  """
  @spec cut(String.t(), non_neg_integer(), pos_integer()) :: {String.t(), non_neg_integer()}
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

  @doc """
  At most `max` bytes of a note that is read in parts, from `offset`: the part,
  where it ends, and `hash/1` of the note when more remains. `was` is the hash
  the part before gave. `:changed` when the note is another text now, or has
  nothing at `offset`.
  """
  @spec part(String.t(), non_neg_integer(), String.t() | nil, pos_integer()) ::
          {:ok, String.t(), non_neg_integer(), String.t() | nil} | :changed
  def part(content, offset, was, max) do
    hash = hash(content)

    if offset > 0 and (offset >= byte_size(content) or was != hash) do
      :changed
    else
      {part, stop} = cut(content, offset, max)
      {:ok, part, stop, if(stop < byte_size(content), do: hash)}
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
