defmodule Engram.Accounts.Export.EntryNamesTest do
  use ExUnit.Case, async: true

  alias Engram.Accounts.Export.EntryNames

  defp place(paths) do
    names = EntryNames.new()
    Enum.map(paths, &EntryNames.place(names, &1))
  end

  test "keeps a normal path as it is, any script included" do
    assert place(["Projects/Plan 2026.md", "日本/メモ.md", "Ünï/ça.canvas"]) ==
             ["Projects/Plan 2026.md", "日本/メモ.md", "Ünï/ça.canvas"]
  end

  test "never absolute, never outside the folder it is unpacked in" do
    for bad <- [
          "/etc/passwd",
          "../../x.md",
          "a/../../x.md",
          "..\\..\\x.md",
          "C:\\x.md",
          "%2e%2e/x.md",
          "..",
          "",
          "/",
          "a\0b\n.md"
        ] do
      [name] = place([bad])
      assert name != ""
      refute String.starts_with?(name, "/"), inspect({bad, name})
      refute ".." in String.split(name, ["/", "\\"]), inspect({bad, name})
      refute name =~ ~r/[[:cntrl:]\\:]/, inspect({bad, name})
    end
  end

  test "names that differ only in case or Unicode form get a suffix before the extension" do
    composed = "caf\u00e9.md"
    decomposed = "cafe\u0301.md"

    assert place(["a/Note.md", "a/note.md", "A/NOTE.md", composed, decomposed, "x", "X"]) ==
             ["a/Note.md", "a/note (2).md", "A/NOTE (3).md", composed, "cafe\u0301 (2).md"] ++
               ["x", "X (2)"]
  end

  test "a suffix that is itself taken moves on" do
    assert place(["n.md", "n (2).md", "N.md"]) == ["n.md", "n (2).md", "N (3).md"]
  end

  test "a file and a folder never share a name" do
    assert place(["Foo.md", "Foo.md/bar.md", "foo.md/baz.md"]) ==
             ["Foo.md", "Foo.md (folder)/bar.md", "foo.md (folder)/baz.md"]

    assert place(["Dir/x.md", "dir"]) == ["Dir/x.md", "dir (2)"]
  end

  test "a suffixed name stays within a file system's 255 bytes" do
    long = String.duplicate("é", 126) <> ".md"
    [first, second] = place([long, long])
    assert first == long
    assert byte_size(second) <= 255
    assert String.ends_with?(second, " (2).md")
    assert String.valid?(second)
  end
end
