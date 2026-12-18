defmodule Engram.Crypto.NameKeysSqlTest do
  # One source for the name stamp in SQL (review of Engram#3073): the
  # fragment macros, the raw-SQL ledgers (`NotePathBlank`,
  # `AttachmentNameKey`) and `WalkSql`'s holder probe each spelled
  # `nonce || version::bytea` by hand. A stamp format change made in
  # `stamp/1` and one copy, not the others, would make a ledger blank or key
  # rows whose stamp the readers call stale.
  use ExUnit.Case, async: true

  alias Engram.Crypto.NameKeys
  require NameKeys

  test "stamp_sql/2 is stamp/1 in SQL" do
    assert NameKeys.stamp_sql("n.path_nonce", "$2") == "(n.path_nonce || $2::bytea)"
  end

  test "the fragment macros are built on stamp_sql/2" do
    assert NameKeys.current_sql() == "? = " <> NameKeys.stamp_sql("?", "?")
    assert NameKeys.not_current_sql() == "? IS DISTINCT FROM " <> NameKeys.stamp_sql("?", "?")
  end

  @owner "lib/engram/crypto/name_keys.ex"

  test "no module in lib/ spells the name stamp by hand" do
    files = Path.wildcard("lib/**/*.ex")
    # SQL only: `nonce || $2`, `|| ?`, `|| '\\x01'`, or a string spliced on.
    by_hand = ~r/nonce\s*\|\|\s*(\$\d|\?|'|"|$)/
    assert "lib/engram/data_migrations/note_path_blank.ex" in files

    for file <- files, file != @owner do
      for line <- String.split(File.read!(file), "\n"),
          line =~ ~r/name_stamp|@stamp_version/ and line =~ by_hand do
        flunk("#{file} spells the name stamp by hand: #{String.trim(line)}")
      end
    end
  end
end
