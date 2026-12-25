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

  test "a part is refused once the note is another text, or has no more" do
    hash = NotesPage.hash("one\ntwo\n")
    assert {:ok, "one\n", 4, ^hash} = NotesPage.part("one\ntwo\n", 0, nil, 6)
    assert {:ok, "two\n", 8, nil} = NotesPage.part("one\ntwo\n", 4, hash, 6)
    assert :changed = NotesPage.part("one\nsix\n", 4, hash, 6)
    assert :changed = NotesPage.part("one\ntwo\n", 8, hash, 6)
  end
end
