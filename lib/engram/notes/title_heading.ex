defmodule Engram.Notes.TitleHeading do
  @moduledoc """
  The `# title` heading a note created from a bare body gets: the one rule for
  every create-from-text path (MCP `create_note`, MCP and REST append onto a
  missing note).
  """

  alias Engram.Notes.{CrdtBridge, Frontmatter}

  @doc """
  The body to store for a NEW note at `path`. A heading only belongs in
  markdown: ahead of a `.canvas` (or any non-markdown) body it breaks the file.
  """
  @spec for_new_path(String.t(), String.t()) :: String.t()
  def for_new_path(path, text) do
    if CrdtBridge.markdown_path?(path),
      do: put(text, Path.basename(path, ".md")),
      else: text
  end

  @doc """
  `content` with `# title` on top unless it already opens with its own H1 or
  with frontmatter. Frontmatter is only properties when it starts at byte 0,
  so a heading above the `---` fence silently turned the block into body text
  in Obsidian (user feedback 2026-10-24). Content that carries frontmatter is
  therefore stored as given, except that blank lines or spaces ahead of the
  fence are dropped: Obsidian only reads the block as properties from byte 0,
  so keeping them would break it just the same. A leading BOM goes with them:
  `String.trim_leading/1` does not count U+FEFF as whitespace, so it would
  otherwise shield the blanks behind it.
  """
  @spec put(String.t(), String.t()) :: String.t()
  def put(content, title) do
    bare = String.replace_prefix(content, "\uFEFF", "")
    {fm, _body} = Frontmatter.split(bare)
    lead = String.trim_leading(bare)
    {lead_fm, _body} = Frontmatter.split(lead)

    cond do
      fm != nil -> content
      lead_fm != nil -> lead
      String.starts_with?(String.trim(content), "# ") -> content
      true -> "# #{title}\n\n#{content}"
    end
  end
end
