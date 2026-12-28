defmodule Engram.MCP.HandlersGetNoteTest do
  use ExUnit.Case, async: true

  alias Engram.MCP.Handlers

  defp note(attrs) do
    Enum.into(attrs, %{title: "Untitled", tags: [], path: "n.md", folder: "", content: ""})
  end

  describe "format_get_note/1 — metadata de-duplication (#731)" do
    test "a note with frontmatter does not re-inject Title or Tags" do
      content = "---\ntitle: My Note\ntags:\n  - project\n---\n# My Note\n\nBody text."
      out = Handlers.format_get_note(note(title: "My Note", tags: ["project"], content: content))

      assert String.starts_with?(out, "**Path:** n.md"),
             "no injected title/tags before Path block"

      refute String.contains?(out, "**Tags:**"), "Tags should come from frontmatter, not injected"
      assert String.contains?(out, content), "note body must be returned verbatim"
    end

    # A Windows vault. While `Frontmatter.split/1` only matched a `\n` opening
    # fence this returned no frontmatter, so both fields were injected on top of
    # the ones the note already declared.
    test "CRLF frontmatter does not re-inject Title or Tags" do
      content = "---\r\ntitle: My Note\r\ntags:\r\n  - project\r\n---\r\n# My Note\r\n\r\nBody."
      out = Handlers.format_get_note(note(title: "My Note", tags: ["project"], content: content))

      assert String.starts_with?(out, "**Path:** n.md"),
             "no injected title/tags before Path block"

      refute String.contains?(out, "**Tags:**"), "Tags should come from frontmatter, not injected"
    end

    test "a note opening with an H2 still gets an injected title (## is not an H1)" do
      content = "## Subheading\n\nBody."
      out = Handlers.format_get_note(note(title: "Real Title", tags: [], content: content))

      assert String.starts_with?(out, "**Title:** Real Title\n")
    end

    test "frontmatter without a tags: key still injects inline-derived tags" do
      content = "---\ntitle: T\n---\nBody with #inline"
      out = Handlers.format_get_note(note(title: "T", tags: ["inline"], content: content))

      assert String.contains?(out, "**Tags:** inline")
    end

    test "frontmatter without a title: key still injects the title" do
      content = "---\ntags:\n  - x\n---\nBody."
      out = Handlers.format_get_note(note(title: "Derived", tags: ["x"], content: content))

      assert String.starts_with?(out, "**Title:** Derived\n")
      refute String.contains?(out, "**Tags:**"), "tags live in frontmatter, not injected"
    end

    # `^\s*title` let `\s*` run across newlines from every line start:
    # quadratic, 5.6 s on 100 KB of blank frontmatter lines, on every read.
    test "a whitespace-heavy frontmatter is linear to check" do
      # No key: the miss is what backtracked.
      content = "---\n" <> String.duplicate(" \n", 100_000) <> "a: 1\n---\nBody."

      {us, out} =
        :timer.tc(fn -> Handlers.format_get_note(note(title: "T", content: content)) end)

      assert String.starts_with?(out, "**Title:** T\n")
      assert us < 1_000_000, "took #{div(us, 1000)} ms"
    end

    test "an indented title: key still counts" do
      content = "---\n  title: T\n---\nBody."
      assert String.starts_with?(Handlers.format_get_note(note(content: content)), "**Path:**")
    end

    test "a key split across lines is not a key" do
      content = "---\ntitle\n: T\n---\nBody."

      assert Handlers.format_get_note(note(title: "T", content: content)) =~
               ~r/\A\*\*Title:\*\* T\n/
    end

    test "nil tags and nil folder render without crashing" do
      out = Handlers.format_get_note(note(title: "N", tags: nil, folder: nil, content: "plain"))

      assert String.contains?(out, "**Title:** N\n")
      assert String.contains?(out, "**Folder:** \n")
      refute String.contains?(out, "**Tags:**")
    end

    test "a frontmatter-less note keeps the injected Title and Tags" do
      content = "Just a plain body, no frontmatter."
      out = Handlers.format_get_note(note(title: "Plain", tags: ["x"], content: content))

      assert String.contains?(out, "**Title:** Plain\n")
      assert String.contains?(out, "**Tags:** x")
      assert String.contains?(out, content)
    end

    # Text put above the note's own H1: a `# T` line on top showed the heading
    # twice, and copying the reply into write_note saved the extra one (#3405).
    test "an H1 below the first line is shown once" do
      content = "On top.\n# T\n\nBody."
      out = Handlers.format_get_note(note(title: "T", tags: [], content: content))

      assert String.starts_with?(out, "**Title:** T\n")
      assert Enum.count(String.split(out, "\n"), &(&1 == "# T")) == 1
    end

    test "a frontmatter-less note that opens with an H1 does not get a duplicate injected title" do
      content = "# Heading\n\nBody."
      out = Handlers.format_get_note(note(title: "Heading", tags: [], content: content))

      # Only the body's own H1: nothing injected above the Path block.
      assert String.starts_with?(out, "**Path:** n.md")
      assert Enum.count(String.split(out, "\n"), &(&1 == "# Heading")) == 1
    end
  end
end
