defmodule Engram.JsonStrings do
  @moduledoc """
  Pre-encodes the large strings of a JSON response in Rust, so `Jason`
  encodes only the small structure around them.

  Jason's string escape builds an iolist on the caller's heap: a slice and
  two list cells per escaped byte. A note body carries a `\\n` every ~60
  bytes, so one 4 MB `get_notes` reply built tens of MB of iolist in the
  request process. `Engram.Native.json_string/1` writes the same bytes
  straight into one off-heap binary, and `Jason.Fragment` embeds it as is.

  `prepare/1` walks plain maps and lists and swaps every string of at least
  `min_bytes/0` for a fragment, and every `Engram.JsonStrings.Text` (a
  string escaped piece by piece, see there) for its fragment; everything
  else (keys, small strings, structs, numbers) is left for Jason. The
  encoded output is byte for byte what Jason alone writes
  (`test/engram/native/json_string_test.exs`).
  """

  alias Engram.JsonStrings.Text

  # Under this, Jason's escape is a few microseconds and builds little; the
  # NIF call and its telemetry event would cost more than they save.
  @min_bytes 1024

  @doc false
  def min_bytes, do: @min_bytes

  @doc "`term` with every string of `min_bytes/0` or more pre-encoded."
  @spec prepare(term()) :: term()
  def prepare(term), do: term |> prepare_sized() |> elem(0)

  @doc """
  `prepare/1`, and the plain bytes it pre-encoded: the summed size of every
  string of `min_bytes/0` or more and every `Text` in `term` (what the
  `Text` was made from, when that is more)
  (`EngramWeb.LargeJson` collects after sending a reply that carried many).
  """
  @spec prepare_sized(term()) :: {term(), non_neg_integer()}
  def prepare_sized(term), do: walk(term, 0)

  @doc """
  `Jason.encode!/1` of one string, quotes included: in Rust from
  `min_bytes/0` up, by Jason under it. Same bytes either way.
  """
  @spec encode(String.t()) :: binary()
  def encode(s) when is_binary(s) and byte_size(s) >= @min_bytes, do: Engram.Native.json_string(s)
  def encode(s) when is_binary(s), do: Jason.encode!(s)

  defp walk(s, sum) when is_binary(s) and byte_size(s) >= @min_bytes,
    do: {Jason.Fragment.new(encode(s)), sum + byte_size(s)}

  defp walk(%Text{bytes: n, read: read} = text, sum),
    do: {Text.fragment(text), sum + max(n, read)}

  defp walk(list, sum) when is_list(list), do: Enum.map_reduce(list, sum, &walk/2)

  defp walk(map, sum) when is_map(map) and not is_struct(map) do
    {pairs, sum} =
      Enum.map_reduce(map, sum, fn {k, v}, acc ->
        {v, acc} = walk(v, acc)
        {{k, v}, acc}
      end)

    {Map.new(pairs), sum}
  end

  defp walk(other, sum), do: {other, sum}
end
