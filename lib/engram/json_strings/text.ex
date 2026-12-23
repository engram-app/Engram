defmodule Engram.JsonStrings.Text do
  @moduledoc """
  A JSON string assembled from pieces that are each escaped once.

  JSON escapes one character at a time, so escaping a string's pieces and
  joining them gives the bytes of escaping the whole. A `get_notes` reply
  with `format: "both"` carries every note body twice, in its text block and
  in `structuredContent`. `shared/1` escapes a body once and returns both: a
  piece for a text block built with `new/1` (a sub-binary of the escaped
  body, not a copy) and the `Jason.Fragment` for the map. The text block is
  then never joined into one binary or escaped again (`Engram.JsonStrings`
  turns a `Text` into its fragment), and the reply bytes do not change.

  `body` is the escaped string without its quotes, as iodata; `bytes` is
  the unescaped size (what `byte_size/1` of the plain string would be).
  `read` is the size of the text it was made from when that is more than was
  kept (a page of a long note): `EngramWeb.LargeJson` weighs what the request
  process still holds, not what it sent.
  """

  alias Engram.JsonStrings

  @enforce_keys [:body, :bytes]
  defstruct [:body, :bytes, read: 0]

  @type t :: %__MODULE__{
          body: iodata(),
          bytes: non_neg_integer(),
          read: non_neg_integer()
        }
  # A `Jason.Fragment` (it declares no type of its own).
  @type fragment :: struct()

  @doc """
  `s` escaped once: `{piece, fragment}`. `piece` goes into `new/1`'s
  iodata; `fragment` is the whole JSON string (quotes included) for a map.
  Both hold the same binary.
  """
  @spec shared(String.t()) :: {t(), fragment()}
  def shared(s) when is_binary(s) do
    esc = JsonStrings.encode(s)

    {%__MODULE__{body: binary_part(esc, 1, byte_size(esc) - 2), bytes: byte_size(s)},
     Jason.Fragment.new(esc)}
  end

  @doc """
  One `Text` from iodata whose elements are plain binaries (escaped here,
  each run of them at once) and already-escaped `Text` pieces (kept as
  they are). `read`: see the moduledoc.
  """
  @spec new(iodata() | t(), non_neg_integer()) :: t()
  def new(iodata, read \\ 0) do
    {pending, out, bytes} = walk(iodata, {[], [], 0})
    %__MODULE__{body: [out, flush(pending)], bytes: bytes, read: read}
  end

  @doc "`text` with `suffix` (plain) after it; a binary stays a binary."
  @spec append(String.t() | t(), String.t()) :: String.t() | t()
  def append(text, suffix) when is_binary(text), do: text <> suffix

  def append(%__MODULE__{body: body, bytes: n} = text, suffix) when is_binary(suffix),
    do: %{text | body: [body, escaped(suffix)], bytes: n + byte_size(suffix)}

  @doc "The JSON string, quotes included, for `Jason` to embed as is."
  @spec fragment(t()) :: fragment()
  def fragment(%__MODULE__{body: body}), do: Jason.Fragment.new([?", body, ?"])

  defp walk(%__MODULE__{body: body, bytes: n}, {pending, out, bytes}),
    do: {[], [out, flush(pending), body], bytes + n}

  defp walk(bin, {pending, out, bytes}) when is_binary(bin),
    do: {[pending, bin], out, bytes + byte_size(bin)}

  defp walk([], acc), do: acc
  defp walk([head | tail], acc), do: walk(tail, walk(head, acc))

  defp walk(byte, {pending, out, bytes}) when is_integer(byte),
    do: {[pending, byte], out, bytes + 1}

  defp flush(pending), do: pending |> IO.iodata_to_binary() |> escaped()

  # `plain`'s JSON escape without the quotes.
  defp escaped(""), do: []

  defp escaped(plain) do
    esc = JsonStrings.encode(plain)
    binary_part(esc, 1, byte_size(esc) - 2)
  end
end
