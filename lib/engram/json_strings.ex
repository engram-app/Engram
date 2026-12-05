defmodule Engram.JsonStrings do
  @moduledoc """
  Pre-encodes the large strings of a JSON response in Rust, so `Jason`
  encodes only the small structure around them.

  Jason's string escape builds an iolist on the caller's heap: a slice and
  two list cells per escaped byte. A note body carries a `\\n` every ~60
  bytes, so one 4 MB `get_notes` reply (its content twice: the text block
  and `structuredContent`) built tens of MB of iolist in the request
  process. `Engram.Native.json_string/1` writes the same bytes straight
  into one off-heap binary, and `Jason.Fragment` embeds it as is.

  `prepare/1` walks plain maps and lists and swaps every string of at least
  `min_bytes/0` for a fragment; everything else (keys, small strings,
  structs, numbers) is left for Jason. The encoded output is byte for byte
  what Jason alone writes (`test/engram/native/json_string_test.exs`).
  """

  # Under this, Jason's escape is a few microseconds and builds little; the
  # NIF call and its telemetry event would cost more than they save.
  @min_bytes 1024

  @doc false
  def min_bytes, do: @min_bytes

  @doc "`term` with every string of `min_bytes/0` or more pre-encoded."
  @spec prepare(term()) :: term()
  def prepare(term)

  def prepare(s) when is_binary(s) and byte_size(s) >= @min_bytes,
    do: Jason.Fragment.new(Engram.Native.json_string(s))

  def prepare(list) when is_list(list), do: Enum.map(list, &prepare/1)

  def prepare(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, prepare(v)} end)

  def prepare(other), do: other
end
