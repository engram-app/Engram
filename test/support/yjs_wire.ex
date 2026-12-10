defmodule Engram.YjsWire do
  @moduledoc """
  lib0 v1 framing for tests that hand-build y-protocols frames: one varint
  writer and one sync frame builder instead of a copy per test file.
  """

  @doc "A lib0 unsigned varint (LEB128)."
  @spec leb128(non_neg_integer()) :: binary()
  def leb128(n) when n < 0x80, do: <<n>>
  def leb128(n), do: <<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>> <> leb128(Bitwise.bsr(n, 7))

  @doc "`<<0, kind, varUint8Array(payload)>>`: a sync step 1 (0), step 2 (1) or update (2)."
  @spec sync_frame(0..2, binary()) :: binary()
  def sync_frame(kind, payload), do: <<0, kind>> <> leb128(byte_size(payload)) <> payload
end
