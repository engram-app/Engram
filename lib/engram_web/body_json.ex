defmodule EngramWeb.BodyJSON do
  @moduledoc """
  Decodes JSON request bodies for `Plug.Parsers` (`EngramWeb.BodyLimits`), in
  Rust (`Engram.Native.json_decode/2`).

  Plug (CVE-2026-130409) decodes a large body in a process capped at 32 MB of
  heap and answers 413 past it. Jason builds an escaped string as a list on
  that heap, so a 5.8 MB note needed about 64 MB: notes well inside the 10 MB
  limit were refused. Rust builds strings off that heap.

  Plug's cap cannot see native memory, so a value limit bounds it here: a
  body made of millions of tiny values is refused as a parse error.
  """

  # About 42 MB of native memory at worst. Real bodies carry their bytes in a
  # few long strings.
  @max_values 500_000

  @spec decode!(binary()) :: term()
  def decode!(body) do
    case Engram.Native.json_decode(body, @max_values) do
      {:ok, term} -> term
      # No body bytes in the message: it can reach logs.
      {:error, :invalid_json} -> raise ArgumentError, "invalid JSON"
      {:error, :too_many_values} -> raise ArgumentError, "too many values in the JSON body"
    end
  end
end
