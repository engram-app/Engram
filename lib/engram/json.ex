defmodule Engram.Json do
  @moduledoc """
  JSON for the whole app: `Jason`'s functions and results, done in Rust
  (`Engram.Native`), with Jason itself for what Rust leaves.

  * Encoding: Rust writes the text and hands back each value it cannot name (a
    `Decimal`, a `Jason.Fragment`, a struct with a `Jason.Encoder`, an integer
    past 64 bits, anything that has no JSON), so `Jason.Encoder` works as
    before and a bad term raises Jason's own error.
  * Decoding: text Rust cannot decode to exactly Jason's term, malformed text
    included, goes to Jason. Errors are Jason's.

  Every JSON path ends here, the libraries' included (`config/config.exs`:
  Phoenix replies and socket messages, request bodies, `jsonb` columns, Req
  replies, ExAws). `test/engram/json_library_guard_test.exs` refuses a call to
  Jason or to the JSON NIFs from anywhere else in `lib/`. Sentry and the log
  formatter keep their own encoder: they must work when the NIF does not.
  """

  alias Engram.Native

  # Under this Jason decodes faster than the NIF call costs
  # (`bench/json_encode.exs`): most socket messages.
  @rust_decode_min 1024

  # The most values and object keys `decode/2` gives Rust.
  @max_values 20_000

  # From here a string on its own (a note body) has a NIF of its own.
  @large_string 1024

  @doc "`Jason.encode!/2`; the one option is `pretty: true | [indent: text]`."
  @spec encode!(term(), keyword()) :: String.t()
  def encode!(term, opts \\ []), do: term |> encode_to_iodata!(opts) |> IO.iodata_to_binary()

  @doc "`Jason.encode_to_iodata!/2`, options as `encode!/2`."
  @spec encode_to_iodata!(term(), keyword()) :: iodata()
  def encode_to_iodata!(term, opts \\ [])

  # One binary, never an iolist, and an error that does not quote the text.
  def encode_to_iodata!(text, []) when is_binary(text) and byte_size(text) >= @large_string,
    do: Native.json_string(text)

  def encode_to_iodata!(term, []) do
    case Native.json_encode(term) do
      json when is_binary(json) -> json
      parts -> Enum.map(parts, &part!/1)
    end
  end

  def encode_to_iodata!(term, pretty: pretty) do
    json = Native.json_encode(term, indent(pretty))
    # A value Rust left could hold more structure to indent.
    if whole?(json), do: json, else: Jason.encode_to_iodata!(term, pretty: pretty)
  end

  @doc "`Jason.encode/1`."
  @spec encode(term()) :: {:ok, String.t()} | {:error, Exception.t()}
  def encode(term) do
    json = Native.json_encode(term)
    if whole?(json), do: {:ok, IO.iodata_to_binary(json)}, else: Jason.encode(term)
  end

  @doc """
  `Jason.decode/2`, with its `objects: :ordered_objects`.

  Text of more than `max_values` values and object keys (20,000) is decoded by
  Jason: a NIF cannot be stopped, and no heap cap sees its memory. Pass
  `max_values: :infinity` only for a reply of our own service, and time any
  higher limit for client text (`EngramWeb.MeteredSerializer` has one).
  """
  @spec decode(iodata(), keyword()) :: {:ok, term()} | {:error, Jason.DecodeError.t()}
  def decode(text, opts \\ []) do
    text = IO.iodata_to_binary(text)
    {max_values, opts} = Keyword.pop(opts, :max_values, @max_values)

    with true <- byte_size(text) >= @rust_decode_min,
         {:ok, term} <- Native.json_decode_exact(text, ordered?(opts), limit(max_values)) do
      {:ok, term}
    else
      _ -> Jason.decode(text, opts)
    end
  end

  @doc "`Jason.decode!/2`, options as `decode/2`."
  @spec decode!(iodata(), keyword()) :: term()
  def decode!(text, opts \\ []) do
    case decode(text, opts) do
      {:ok, term} -> term
      {:error, error} -> raise error
    end
  end

  @doc """
  Decodes a request body for `Plug.Parsers` (`EngramWeb.BodyLimits`), or raises
  past `max_values` values and object keys.

  Plug (CVE-2026-130409) decodes a large body in a process capped at 32 MB of
  heap and answers 413 past it. Rust builds strings off that heap, where Plug's
  cap cannot see them, so the value limit bounds a body made of millions of
  tiny values. Never handed to Jason: its escape lists refused a 5.8 MB note.
  """
  @spec decode_body!(binary(), pos_integer()) :: term()
  def decode_body!(body, max_values) do
    case Native.json_decode(body, max_values) do
      {:ok, term} -> term
      # No body bytes in the message: it can reach logs.
      {:error, :invalid_json} -> raise ArgumentError, "invalid JSON"
      {:error, :too_many_values} -> raise ArgumentError, "too many values in the JSON body"
    end
  end

  @doc """
  `term` already encoded, for a library that will call Jason on it (Req's
  `json:` option).
  """
  # A `Jason.Fragment`, which declares no type of its own.
  @spec fragment(term()) :: struct()
  def fragment(term), do: term |> encode_to_iodata!() |> Jason.Fragment.new()

  # Rust wrote all of it (a long string is a part of its own).
  defp whole?(json), do: is_binary(json) or Enum.all?(json, &is_binary/1)

  defp part!(json) when is_binary(json), do: json
  defp part!({false, value}), do: Jason.encode_to_iodata!(value)
  defp part!({true, key}), do: key |> to_string() |> Jason.encode_to_iodata!()

  defp indent(true), do: "  "
  defp indent(indent: text), do: text

  defp limit(:infinity), do: 0xFFFF_FFFF
  defp limit(max_values), do: max_values

  defp ordered?([]), do: false
  defp ordered?(objects: :ordered_objects), do: true
end
