defmodule Engram.MCP.NotesPageTest do
  use ExUnit.Case, async: true

  alias Engram.MCP.NotesPage

  defp parts(text, max, offset \\ 0, acc \\ []) do
    {part, stop} = NotesPage.cut(text, offset, max)
    acc = [part | acc]
    if stop < byte_size(text), do: parts(text, max, stop, acc), else: Enum.reverse(acc)
  end

  test "parts join back to the text, within the size, and start at headings" do
    text = Enum.map_join(1..40, "\n", &"## H#{&1}\n\n#{String.duplicate("word ", 30)}")
    parts = parts(text, 1_000)
    assert IO.iodata_to_binary(parts) == text
    assert length(parts) > 1
    assert Enum.all?(parts, &(byte_size(&1) <= 1_000 and String.starts_with?(&1, "## H")))
  end

  test "text with no line break is cut between characters" do
    text = String.duplicate("é€😀", 500)

    for max <- 10..14 do
      parts = parts(text, max)
      assert IO.iodata_to_binary(parts) == text
      assert Enum.all?(parts, &String.valid?/1)
    end
  end

  test "invalid UTF-8 still ends" do
    text = :binary.copy(<<0x80>>, 100)
    assert IO.iodata_to_binary(parts(text, 7)) == text
  end

  test "cursors round-trip, and one outside the call's paths is refused" do
    cursor = NotesPage.encode(2, 50, "abc")
    assert {:ok, %{index: 2, offset: 50, hash: "abc"}} = NotesPage.decode(cursor, 3)
    assert :error = NotesPage.decode(cursor, 2)
    for bad <- ["", "zz", 7], do: assert(:error = NotesPage.decode(bad, 3))
  end
end
