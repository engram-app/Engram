defmodule Engram.Native.Utf8OffsetsTest do
  # async: false — the leak test reads a process-wide counter.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Engram.Native

  # Oracle: the byte offset at every UTF-16 offset that starts a character.
  defp starts(text) do
    text
    |> String.codepoints()
    |> Enum.scan({0, 0}, fn <<c::utf8>> = cp, {units, bytes} ->
      {units + if(c >= 0x10000, do: 2, else: 1), bytes + byte_size(cp)}
    end)
    |> Map.new()
    |> Map.put(0, 0)
  end

  @units ["a", " ", "\n", "é", "€", "📝", "🚀", <<0x301::utf8>>, "[[x]]"]

  defp text, do: StreamData.list_of(StreamData.member_of(@units)) |> StreamData.map(&Enum.join/1)

  property "is the byte offset of each UTF-16 offset, and undoes utf16_offsets/2" do
    check all(
            t <- text(),
            picks <- StreamData.list_of(StreamData.integer(0..1_000)),
            max_runs: 2_000
          ) do
      starts = starts(t)
      units = starts |> Map.keys() |> Enum.sort() |> List.to_tuple()
      at = picks |> Enum.map(&elem(units, rem(&1, tuple_size(units)))) |> Enum.sort()
      bytes = Native.utf8_offsets(t, at)
      assert bytes == Enum.map(at, &Map.fetch!(starts, &1))
      assert Native.utf16_offsets(t, bytes) == at
    end
  end

  test "golden cases" do
    assert Native.utf8_offsets("", []) == []
    assert Native.utf8_offsets("", [0]) == [0]
    assert Native.utf8_offsets("a📝é€b", [0, 1, 3, 4, 5, 6]) == [0, 1, 5, 7, 10, 11]

    # Inside a surrogate pair, past the end, unsorted: no offsets, no raise.
    for bad <- [[2], [7], [5, 1]], do: assert(Native.utf8_offsets("a📝é€b", bad) == nil)
  end

  test "large inputs go to the dirty scheduler and agree with the inline one" do
    big = String.duplicate("prose 📝 ", 10_000)
    at = [0, 6, 90_000]
    assert Native.utf8_offsets(big, at) == [0, 6, byte_size(big)]
    assert Native.utf8_offsets(big, at) == elem(Native.utf8_offsets_nif(big, at), 0)
    assert Native.utf8_offsets(big, at) == elem(Native.utf8_offsets_dirty_nif(big, at), 0)
  end

  describe "memory standard" do
    test "native peak is the output list, not the text" do
      big = String.duplicate("prose 📝 ", 200_000)
      at = Enum.to_list(0..89_991//9)
      {_, peak} = Native.utf8_offsets_dirty_nif(big, at)
      assert peak <= 8 * length(at) + 1_024
    end

    test "repeated calls leak nothing" do
      Engram.NativeLeak.assert_no_leak(fn -> Native.utf8_offsets_nif("a📝 [[b]]", [0, 3, 5]) end)
    end
  end

  test "16 KB runs on the calling scheduler, a byte more dirty" do
    Engram.NativeScheduled.assert_scheduled(
      :utf8_offsets,
      &Native.utf8_offsets(String.duplicate("a", &1), [0])
    )
  end
end
