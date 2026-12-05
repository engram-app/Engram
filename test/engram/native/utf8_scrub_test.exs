defmodule Engram.Native.Utf8ScrubTest do
  # async: false: the leak test reads a process-wide counter.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Engram.Native
  alias Engram.Notes.Helpers

  @moduletag timeout: 300_000

  # The Elixir scrub `Helpers.scrub_utf8/1` ran before it moved to Rust
  # (origin/main e5e5e3d28), kept here as the oracle. Its output is stored
  # and hashed (`content_hash`), so the Rust one must equal it byte for byte.
  defp oracle(str), do: if(String.valid?(str), do: str, else: oracle(str, <<>>))
  defp oracle(<<>>, acc), do: acc
  defp oracle(<<cp::utf8, rest::binary>>, acc), do: oracle(rest, <<acc::binary, cp::utf8>>)
  defp oracle(<<_bad, rest::binary>>, acc), do: oracle(rest, <<acc::binary, "\u{FFFD}">>)

  # Valid text with invalid bytes spliced in: truncated sequences, stray
  # continuation bytes, surrogates, overlongs, past-U+10FFFF lead bytes.
  defp mixed do
    piece =
      one_of([
        string(:printable),
        string(:utf8),
        binary(),
        member_of([
          <<0xE2, 0x82>>,
          <<0x80>>,
          <<0xED, 0xA0, 0x80>>,
          <<0xC0, 0x80>>,
          <<0xF4, 0x90, 0x80, 0x80>>,
          <<0xF8>>,
          <<0xFF, 0xFE>>
        ])
      ])

    map(list_of(piece, max_length: 20), &IO.iodata_to_binary/1)
  end

  property "equals the Elixir scrub on any bytes" do
    check all(bytes <- mixed(), max_runs: 1_000) do
      assert Helpers.scrub_utf8(bytes) == oracle(bytes)
    end
  end

  test "nil (no copy) for valid text, the scrubbed text otherwise" do
    assert Native.utf8_scrub("héllo 東京 🙂") == nil
    assert Native.utf8_scrub(<<"a", 0xE2, 0x82, "b">>) == "a\u{FFFD}\u{FFFD}b"
  end

  test "the dirty path (over 16 KB) gives the same answers" do
    big = String.duplicate(<<"ok ", 0xFF>>, 10_000)
    assert Native.utf8_scrub(big) == oracle(big)
    assert Native.utf8_scrub(String.duplicate("é", 20_000)) == nil
  end

  test "the boundary form reports a scrub only when it scrubs" do
    ref = make_ref()
    me = self()

    :telemetry.attach(
      "utf8-#{inspect(ref)}",
      [:engram, :notes, :utf8_scrub],
      fn _, _, meta, _ -> send(me, {ref, meta.boundary}) end,
      nil
    )

    try do
      assert Helpers.scrub_utf8("fine", :read) == "fine"
      refute_received {^ref, _}
      assert Helpers.scrub_utf8(<<"x", 0xFF>>, :read) == "x\u{FFFD}"
      assert_received {^ref, :read}
    after
      :telemetry.detach("utf8-#{inspect(ref)}")
    end
  end

  describe "memory standard" do
    test "valid input allocates nothing native; invalid about its output" do
      {nil, peak} = Native.utf8_scrub_dirty_nif(String.duplicate("a", 1_000_000))
      assert peak <= 65_536

      bad = String.duplicate(<<0xFF>>, 100_000)
      {_, peak} = Native.utf8_scrub_dirty_nif(bad)
      # The output (3 bytes per bad byte) in a String grown by doubling.
      assert peak <= 6 * byte_size(bad) + 65_536
    end

    test "no leak" do
      bad = <<"a", 0xFF, "b">>
      Engram.NativeLeak.assert_no_leak(fn -> Native.utf8_scrub_nif(bad) end)
    end
  end
end
