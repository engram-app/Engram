defmodule Engram.Folders.WalkDepthTest do
  # One cap for every folder chain walk (review of Engram#3073): the SQL
  # walks (`WalkSql`'s moved chain, `NotePathBlank`'s opens check,
  # `FolderTable`'s moved seq) and the Elixir walks (`Rows`) each carried
  # their own 512. A cap raised in one place and not the others would let
  # one walk open a chain another calls cyclic.
  use ExUnit.Case, async: true

  alias Engram.Folders.WalkSql
  require WalkSql

  test "the walk cap is one shared value, embedded in the SQL walks" do
    depth = WalkSql.max_depth()
    assert is_integer(depth) and depth > 0
    assert WalkSql.moved_chain() =~ "up.d < #{depth}"
  end

  # `Engram.Search.NameTerms` caps a search scope's descendant walk at 32
  # levels on purpose (a breadth budget, not a cycle cut), so it keeps its own.
  @own_cap ~w(lib/engram/folders/walk_sql.ex lib/engram/search/name_terms.ex)

  test "no chain walk in lib/ hard-codes its own depth" do
    files = Path.wildcard("lib/**/*.ex")
    assert "lib/engram/data_migrations/note_path_blank.ex" in files
    assert "lib/engram/notes.ex" in files

    for file <- files,
        file not in @own_cap,
        text = File.read!(file),
        text =~ ~r/\b(up\.)?d(epth)?\s*[<>]=?\s*\d+|@max_depth\s+\d+/ do
      flunk("#{file} hard-codes a folder walk depth; use WalkSql.max_depth/0")
    end
  end
end
