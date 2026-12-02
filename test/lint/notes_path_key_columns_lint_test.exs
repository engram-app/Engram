defmodule Engram.NotesPathKeyColumnsLintTest do
  @moduledoc """
  Release O stops every read and write of the four notes link-key columns
  release P drops: `path_ci_hmac`, `path_ci_id`, `path_length`, `path_len`.
  P is safe to roll back to O only while O names none of them on `notes`.

  Attachments keep their own `path_ci_hmac`/`path_length` (attachment
  link resolution), so a mention is allowed only in the files below, and
  only where the line reads the `Attachment` schema or builds its keys.
  Migrations (`priv/`) are outside `lib/` and not checked.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)
  @columns ~w(path_ci_hmac path_ci_id path_length path_len)
  @pattern ~r/\b(#{Enum.join(@columns, "|")})\b/

  # File => why it may mention the attachments' columns.
  @attachment_files %{
    "engram/attachments.ex" => "the attachment writer",
    "engram/attachments/attachment.ex" => "the attachment schema",
    "engram/links.ex" => "attachment candidate parts and `path_keys/3`",
    "engram/data_migrations/link_resolution_keys.ex" => "moduledoc (attachments, edges)",
    "engram/notes/path_writes.ex" => "moduledoc history"
  }

  test "the Note schema has none of the four columns" do
    fields = Engram.Notes.Note.__schema__(:fields) |> Enum.map(&Atom.to_string/1)
    assert Enum.filter(@columns, &(&1 in fields)) == []
  end

  test "no lib file outside the attachment allowlist names the four columns" do
    hits =
      for path <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          rel = Path.relative_to(path, @lib),
          not Map.has_key?(@attachment_files, rel),
          not String.starts_with?(rel, "engram/attachments/"),
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~ @pattern,
          do: "#{rel}:#{n}: #{String.trim(line)}"

    assert hits == [], Enum.join(hits, "\n")
  end

  test "the notes ids of the columns (`path_ci_id`, `path_len`) appear nowhere in lib" do
    hits =
      for path <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~ ~r/\b(path_ci_id|path_len)\b/,
          do: "#{Path.relative_to(path, @lib)}:#{n}"

    assert hits == [], Enum.join(hits, "\n")
  end
end
