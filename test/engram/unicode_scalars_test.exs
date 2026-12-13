defmodule Engram.UnicodeScalarsTest do
  use ExUnit.Case, async: true

  alias Engram.UnicodeScalars

  test "every code point but the surrogates, in order" do
    {count, first, last, surrogates} =
      Enum.reduce(UnicodeScalars.stream(), {0, nil, nil, 0}, fn cp, {n, f, _, s} ->
        {n + 1, f || cp, cp, if(cp in 0xD800..0xDFFF, do: s + 1, else: s)}
      end)

    assert {count, first, last, surrogates} == {1_112_064, 0, 0x10FFFF, 0}
    assert UnicodeScalars.count() == count
  end

  test "is lazy: a stream, not a materialized list" do
    refute is_list(UnicodeScalars.stream())
  end
end
