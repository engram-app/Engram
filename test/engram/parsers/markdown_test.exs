defmodule Engram.Parsers.MarkdownTest do
  use ExUnit.Case, async: true

  alias Engram.Parsers.Markdown

  @simple_note """
  # Hello World

  This is the intro paragraph.

  ## Section One

  Content of section one.

  ## Section Two

  Content of section two.
  """

  @frontmatter_note """
  ---
  tags: [health, fitness]
  title: My Custom Title
  ---
  # Hello World

  Intro text.

  ## Details

  More content here.
  """

  # ---------------------------------------------------------------------------
  # parse/2 — basic structure
  # ---------------------------------------------------------------------------

  describe "parse/2 v5 structure" do
    test "the heading path is a list too, and a heading may hold the separator" do
      body = String.duplicate("word ", 120)
      [chunk] = Markdown.parse("# X\n## A > B\n#{body}", "X.md")
      assert chunk.headings == ["X", "A > B"]
      assert chunk.heading_path == "X > A > B"
    end

    test "small sections join into one chunk" do
      assert [_one] = Markdown.parse("## A\nalpha\n## B\nbeta\n", "T.md")
    end
  end

  # R3c: aliases join the first dense chunk's lead line; every prefix had
  # them before (`legacy: true` still does), so an alias edit re-embedded
  # the whole note.
  describe "parse/2 aliases in the lead" do
    # What precedes the chunk text, without the blank line.
    defp embed_prefix(%{embed_text: e, text: t}),
      do: e |> binary_part(0, byte_size(e) - byte_size(t)) |> String.trim_trailing("\n")

    defp first_prefix(content, path \\ "T.md", opts \\ []),
      do: content |> Markdown.parse(path, opts) |> hd() |> embed_prefix()

    # B3
    test "every alias form reaches the lead" do
      for fm <- [
            "aliases: [A, B]",
            "aliases:\n  - A\n  - B",
            "aliases: A\nalias: B",
            "alias: [A, B]"
          ] do
        assert first_prefix("---\n#{fm}\n---\nbody") == "(aka A, B)", fm
        assert first_prefix("---\n#{fm}\n---\n# T\nbody") == "T\n(aka A, B)", fm
        assert first_prefix("---\n#{fm}\n---\nbody", "T.md", legacy: true) == "T (aka A, B)", fm
      end
    end

    test "an alias is on the first chunk only" do
      two = "## A\n#{String.duplicate("alpha ", 100)}\n## B\n#{String.duplicate("beta ", 120)}"
      [c0, c1 | _] = Markdown.parse("---\naliases: [Zed]\n---\n" <> two, "T.md")
      assert embed_prefix(c0) == "A\n(aka Zed)"
      assert embed_prefix(c1) == "B"
      refute c1.context_text =~ "Zed"

      [_c0, c1 | _] = Markdown.parse("---\naliases: [Zed]\n---\n" <> two, "T.md", legacy: true)
      assert embed_prefix(c1) == "T (aka Zed) > B"
    end

    # B4
    test "a comma scalar is one alias" do
      assert first_prefix("---\naliases: a, b\n---\nbody") == "(aka a, b)"
    end

    # B5
    test "numbers count, nulls maps and blanks do not" do
      assert Markdown.aliases(%{"aliases" => [2024, nil, %{"a" => "b"}, ""]}, "T") == ["2024"]
    end

    # B7
    test "aliases equal to the title or each other are dropped" do
      assert Markdown.aliases(%{"aliases" => ["T", "t", " T "]}, "T") == []
      assert Markdown.aliases(%{"aliases" => ["Ab", "aB", "c"]}, "T") == ["Ab", "c"]
    end

    # B9
    test "a BOM before the fence still reads the aliases" do
      chunks = Markdown.parse("\uFEFF---\naliases: [x]\n---\nbody", "T.md")
      assert embed_prefix(hd(chunks)) == "(aka x)"
      assert Enum.map(chunks, & &1.heading_path) == ["", "frontmatter"]
    end

    # B1
    test "bad YAML still chunks, with no aliases" do
      chunks = Markdown.parse("---\naliases: [x\n  bad: : :\n---\nbody", "T.md")
      assert [%{text: "body", embed_text: "body"} = c | _] = chunks
      assert embed_prefix(c) == ""
    end
  end

  describe "parse/2 canvas and property notes" do
    # F12
    test "a canvas's card text is the dense input of its first chunk" do
      card = String.duplicate("launch plan review ", 50)
      nodes = for i <- 1..3, do: %{"id" => "n#{i}", "type" => "text", "text" => "#{i} #{card}"}
      nodes = nodes ++ [%{"id" => "f", "type" => "file", "file" => "Other.md"}]
      json = Jason.encode!(%{"nodes" => nodes, "edges" => []})
      assert byte_size(json) > 2_900

      chunks = Markdown.parse(json, "Board.canvas")
      assert [first | rest] = chunks
      assert first.kind == "canvas_dense"
      assert Enum.all?(rest, &(&1.kind == "data"))

      assert length(chunks) ==
               length(Engram.Native.chunk(json, "", "Board", [], nil, {false, Markdown.sizes(5)}))

      cards = String.replace_prefix(first.embed_text, "Board\n\n", "")
      assert byte_size(cards) <= 2_048
      assert cards =~ "1 launch plan" and String.valid?(cards)
      refute cards =~ "Other.md"
    end

    test "a canvas with no text cards stays keyword-only" do
      json = Jason.encode!(%{"nodes" => [%{"id" => "f", "type" => "file", "file" => "a.md"}]})
      assert Enum.all?(Markdown.parse(json, "B.canvas"), &(&1.kind == "data"))
    end

    # B8
    test "a property-only note is one dense chunk" do
      assert [%{kind: "frontmatter_dense", embed_text: e}] =
               Markdown.parse("---\nproject: zanzibar\n---\n", "Plan.md")

      # No file-name title (R3c): the values alone.
      assert e == "zanzibar"
    end
  end

  describe "parse/2 description lead" do
    @two_sections "## A\n#{String.duplicate("alpha ", 100)}\n## B\n#{String.duplicate("beta ", 120)}"

    test "type and description lead the first chunk only" do
      fm = "---\ntype: Playbook\ndescription: Restore a backup\n---\n"
      [c0, c1, %{kind: "frontmatter"}] = Markdown.parse(fm <> @two_sections, "T.md")
      assert String.starts_with?(c0.embed_text, "A\nPlaybook: Restore a backup\n\n## A")
      assert String.starts_with?(c0.context_text, "A\nPlaybook: Restore a backup\n\n")
      assert String.starts_with?(c1.embed_text, "B\n\n## B")
    end

    test "a long description is one line cut at 200 bytes" do
      desc = String.duplicate("é long words ", 100)
      lead = Markdown.lead(%{"description" => "line one\n" <> desc})
      assert byte_size(lead) <= 200 and String.valid?(lead)
      assert String.starts_with?(lead, "line one é long")
    end

    test "a type alone adds nothing" do
      assert Markdown.lead(%{"type" => "Playbook"}) == nil
      [c0 | _] = Markdown.parse("---\ntype: Playbook\n---\n" <> @two_sections, "T.md")
      assert String.starts_with?(c0.embed_text, "A\n\n## A")
    end

    test "trust, lifecycle, filter keys and dates never reach a dense input" do
      fm = """
      ---
      tags: [tagzz]
      resource: reszz
      generated: {by: "human:genzz", at: "2026-08-21T10:00:00Z"}
      verified: verzz
      status: statzz
      stale_after: 2027-01-01
      sources: [srczz]
      created: 2026-01-02
      ---
      """

      # Properties alone: no title (R3c) and only filter keys, so nothing is
      # dense at all.
      assert fm |> Markdown.parse("T.md") |> Enum.map(& &1.kind) == ["frontmatter"]

      for content <- [fm <> @two_sections] do
        embeds =
          content
          |> Markdown.parse("T.md")
          |> Enum.filter(&Markdown.dense_kind?(&1.kind))
          |> Enum.map_join("\n", & &1.embed_text)

        assert embeds != ""
        refute embeds =~ ~r/zz|2026|2027/, embeds
      end
    end
  end

  describe "parse/2 review fixes (PR #2084)" do
    test "a merged chunk counts its sections" do
      [c] = Markdown.parse("## A\nalpha\n## B\nbeta\n", "T.md")
      assert c.section_count in [1, 2]

      assert Enum.all?(
               Markdown.parse("## A\n#{String.duplicate("x ", 400)}", "T.md"),
               &(&1.section_count == 1)
             )
    end

    test "a long type is cut to 64 bytes in the lead" do
      lead = Markdown.lead(%{"type" => String.duplicate("t", 500), "description" => "d"})
      assert lead == String.duplicate("t", 64) <> ": d"
    end
  end

  describe "parse/2 malformed input" do
    # D6: parse/2 scrubs invalid UTF-8 before the NIF, so the note still
    # indexes (a replacement char per bad sequence); the NIF alone refuses
    # it with an ArgumentError, never a panic.
    test "invalid UTF-8 is scrubbed, not a crash" do
      bad = "## A\nbefore " <> <<0xFF, 0xFE>> <> " after"
      assert [%{text: text}] = Markdown.parse(bad, "T.md")
      assert String.valid?(text) and text =~ "before" and text =~ "after"

      assert_raise ArgumentError, fn ->
        Engram.Native.chunk(bad, "", "T", [], nil, {false, Markdown.sizes(5)})
      end
    end
  end

  describe "parse/2 basic structure" do
    test "returns list of chunks" do
      chunks = Markdown.parse(@simple_note, "Test/Hello World.md")
      assert is_list(chunks)
      assert chunks != []
    end

    test "each chunk has required fields" do
      [chunk | _] = Markdown.parse(@simple_note, "Test/Hello World.md")
      assert Map.has_key?(chunk, :position)
      assert Map.has_key?(chunk, :text)
      assert Map.has_key?(chunk, :context_text)
      assert Map.has_key?(chunk, :heading_path)
      assert Map.has_key?(chunk, :char_start)
      assert Map.has_key?(chunk, :char_end)
    end

    test "positions are sequential starting at 0" do
      chunks = Markdown.parse(@simple_note, "Test/Hello World.md")
      positions = Enum.map(chunks, & &1.position)
      assert positions == Enum.to_list(0..(length(chunks) - 1))
    end

    test "char offsets are non-negative and char_end > char_start" do
      chunks = Markdown.parse(@simple_note, "Test/Hello World.md")

      Enum.each(chunks, fn chunk ->
        assert chunk.char_start >= 0
        assert chunk.char_end > chunk.char_start
      end)
    end

    test "returns empty list for empty content" do
      assert Markdown.parse("", "Test/Empty.md") == []
    end

    test "returns single chunk for note with no headings" do
      content = "Just a paragraph with no headings."
      chunks = Markdown.parse(content, "Test/NoHeadings.md")
      assert length(chunks) == 1
    end
  end

  # ---------------------------------------------------------------------------
  # heading_path extraction
  # ---------------------------------------------------------------------------

  describe "heading_path" do
    test "root section has title-only heading path" do
      chunks = Markdown.parse(@simple_note, "Test/Hello World.md")
      root = Enum.find(chunks, &(&1.position == 0))
      assert root.heading_path == "Hello World"
    end

    test "subsections include parent headings" do
      # Sections of 512 B and over stay apart (min512), so each has its path.
      filler = String.duplicate("word ", 110)

      note =
        String.replace(
          @simple_note,
          "Content of section one.",
          "Content of section one. #{filler}"
        )

      note = String.replace(note, "This is the intro paragraph.", "Intro. #{filler}")
      note = String.replace(note, "Content of section two.", "Content of section two. #{filler}")
      chunks = Markdown.parse(note, "Test/Hello World.md")
      section_one = Enum.find(chunks, &String.contains?(&1.text, "Content of section one"))
      assert section_one.heading_path == "Hello World > Section One"
    end

    test "nested headings build full hierarchy" do
      content = """
      # Top

      ## Middle

      ### Bottom

      Leaf content.
      """

      chunks = Markdown.parse(content, "Test/Nested.md")
      leaf = Enum.find(chunks, &String.contains?(&1.text, "Leaf content"))
      assert leaf.heading_path == "Top > Middle > Bottom"
    end
  end

  # ---------------------------------------------------------------------------
  # path-free context (R3c)
  # ---------------------------------------------------------------------------

  describe "context_text" do
    # A rename or a move must not change a chunk: the folder is a filter
    # (`folder:`), not meaning. `legacy: true` is the old input.
    test "the folder is not in the inputs" do
      [first | _] = Markdown.parse(@simple_note, "Health/Hello World.md")
      assert String.starts_with?(first.context_text, "Hello World")
      refute first.context_text =~ "Health" or first.embed_text =~ "Health"

      [old | _] = Markdown.parse(@simple_note, "Health/Hello World.md", legacy: true)
      assert String.starts_with?(old.context_text, "Health > Hello World")
    end

    test "the file name is never the title" do
      [first] = Markdown.parse("Just a paragraph.", "Work/Quarterly Plan.md")
      assert first.context_text == "Just a paragraph."
      assert first.embed_text == "Just a paragraph."
      assert first.heading_path == ""

      [old] = Markdown.parse("Just a paragraph.", "Work/Quarterly Plan.md", legacy: true)
      assert old.context_text == "Work > Quarterly Plan\n\nJust a paragraph."
      assert old.embed_text == "Quarterly Plan\n\nJust a paragraph."
    end

    test "the same note chunks the same after a rename or a move" do
      for content <- [@simple_note, @frontmatter_note, "no title\n\n## H\nbody"] do
        assert Markdown.parse(content, "a/b/One.md") == Markdown.parse(content, "Two.md")
      end
    end

    test "no folder prefix for root-level notes" do
      content = "# Standalone\n\nSome text."
      chunks = Markdown.parse(content, "Standalone.md")
      [first | _] = chunks
      refute String.starts_with?(first.context_text, " > ")
      assert String.contains?(first.context_text, "Standalone")
    end

    test "context_text includes heading_path" do
      chunks = Markdown.parse(@simple_note, "Health/Hello World.md")
      section = Enum.find(chunks, &String.contains?(&1.text, "Content of section one"))
      assert String.contains?(section.context_text, "Section One")
    end

    test "context_text ends with the chunk text" do
      chunks = Markdown.parse(@simple_note, "Test/Hello World.md")

      Enum.each(chunks, fn chunk ->
        assert String.ends_with?(chunk.context_text, chunk.text)
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # frontmatter handling
  # ---------------------------------------------------------------------------

  describe "frontmatter handling" do
    test "strips frontmatter from body chunk text" do
      chunks = Markdown.parse(@frontmatter_note, "Test/Tagged.md")
      body_chunks = Enum.reject(chunks, &(&1.heading_path == "frontmatter"))
      all_text = Enum.map_join(body_chunks, " ", & &1.text)
      refute String.contains?(all_text, "tags:")
      refute String.contains?(all_text, "---")
    end

    test "uses frontmatter title in heading_path" do
      chunks = Markdown.parse(@frontmatter_note, "Test/Tagged.md")
      [first | _] = chunks
      assert String.contains?(first.heading_path, "My Custom Title")
    end

    test "emits a trailing synthetic frontmatter chunk when frontmatter exists" do
      content = "---\nstatus: done\nauthor: todd\n---\n# H\n\nbody text\n"
      chunks = Markdown.parse(content, "a/n.md")

      fm = List.last(chunks)
      assert fm.heading_path == "frontmatter"
      assert fm.text =~ "status: done"
      assert fm.text =~ "author: todd"
      assert fm.char_start == 0 and fm.char_end == 0
      assert fm.position == length(chunks) - 1
    end

    test "no synthetic chunk without frontmatter" do
      chunks = Markdown.parse("# H\n\nbody\n", "a/n.md")
      refute Enum.any?(chunks, &(&1.heading_path == "frontmatter"))
    end

    test "frontmatter-only note yields just the frontmatter chunk" do
      chunks = Markdown.parse("---\nstatus: done\n---\n", "a/n.md")
      assert [%{heading_path: "frontmatter"}] = chunks
    end

    # #1605: the strip measured the frontmatter in BYTES and sliced the note
    # in GRAPHEMES, so every multibyte character cut one more from the body.
    test "multibyte frontmatter keeps the whole body" do
      content = "---\ntitle: 日本語のノート\n---\nHello world this is the body."
      [body | _] = Markdown.parse(content, "a/n.md")
      assert body.text == "Hello world this is the body."
    end

    test "CRLF frontmatter keeps the whole body and still emits the frontmatter chunk" do
      content = "---\r\ntitle: T\r\n---\r\nHello world this is the body.\r\n"
      chunks = Markdown.parse(content, "a/n.md")

      [body | _] = chunks
      assert body.text == "Hello world this is the body."
      # v3 normalises whitespace, so the block loses its trailing newline.
      assert %{text: "title: T"} = List.last(chunks)
    end

    test "a closing fence at EOF is indexed once, as the frontmatter chunk" do
      chunks = Markdown.parse("---\nstatus: done\n---", "a/n.md")
      assert [%{heading_path: "frontmatter"}] = chunks
    end
  end

  # ---------------------------------------------------------------------------
  # large content sub-chunking
  # ---------------------------------------------------------------------------

  describe "sub-chunking" do
    test "splits very long sections into multiple chunks" do
      # Generate ~3000 chars — roughly 750 tokens, above 512 threshold
      long_section = String.duplicate("word ", 600)
      content = "# Long\n\n" <> long_section

      chunks = Markdown.parse(content, "Test/Long.md")
      assert length(chunks) > 1
    end

    test "sub-chunks share the same heading_path" do
      long_section = String.duplicate("word ", 600)
      content = "# Long\n\n" <> long_section

      chunks = Markdown.parse(content, "Test/Long.md")
      heading_paths = Enum.map(chunks, & &1.heading_path) |> Enum.uniq()
      assert length(heading_paths) == 1
    end
  end

  # ---------------------------------------------------------------------------
  # Hard size cap
  #
  # Every chunk's text is embedded by Voyage, which rejects an oversized input
  # with a permanent HTTP 400 — no retry fixes it, so the note is parked on a
  # 6h poison cooldown and re-tried forever (prod, 2026-09-09). The word-boundary
  # splitter is best-effort; these cases have no word boundary to split on, so
  # the cap has to hold regardless of the input's shape.
  # ---------------------------------------------------------------------------

  describe "chunk size cap" do
    @max_chunk_chars 2048

    defp assert_all_capped(chunks) do
      refute chunks == []

      for chunk <- chunks do
        assert byte_size(chunk.text) <= @max_chunk_chars,
               "chunk text is #{byte_size(chunk.text)} bytes, over the #{@max_chunk_chars} cap"

        assert String.valid?(chunk.text), "chunk text was split mid-codepoint"
      end
    end

    test "caps a space-free run (base64 data URI, long URL, minified blob)" do
      blob = String.duplicate("A", 60_000)

      "# Title\n\n![img](data:image/png;base64,#{blob})\n"
      |> Markdown.parse("Test/Blob.md")
      |> assert_all_capped()
    end

    test "caps an oversized frontmatter block" do
      ("---\nnote: " <> String.duplicate("x y ", 30_000) <> "\n---\n\n# T\n\nbody\n")
      |> Markdown.parse("Test/Frontmatter.md")
      |> assert_all_capped()
    end

    test "caps space-free multibyte text without splitting mid-codepoint" do
      # CJK has no spaces to split on, and each char is 3 bytes — a
      # grapheme-counted cap would overshoot the byte budget ~3x.
      ("# 見出し\n\n" <> String.duplicate("日本語", 20_000))
      |> Markdown.parse("Test/CJK.md")
      |> assert_all_capped()
    end

    # Scoped to a body with no spaces, so the word splitter has no boundary to
    # drop — packing at word boundaries is lossy by design (it collapses the
    # space it split on), and that predates the cap. What must not lose or
    # duplicate a byte is the hard split itself.
    # The heading line stays in the chunk text on purpose — the BM25 leg indexes
    # `text`, not `context_text`, so stripping it would make headings invisible
    # to keyword search. What must not happen is the packer flushing it alone:
    # a bare "#" embeds to a meaningless vector and still costs a Qdrant point.
    test "a heading before an oversized run does not leave a runt chunk" do
      for body <- [
            String.duplicate("A", 10_000),
            "https://x.example/" <> String.duplicate("a", 5_000)
          ] do
        chunks = Markdown.parse("# Heading\n\n" <> body, "Test/Runt.md")

        assert length(chunks) > 1

        refute Enum.any?(chunks, &(byte_size(&1.text) < 20)),
               "runt chunks: #{inspect(Enum.filter(chunks, &(byte_size(&1.text) < 20)) |> Enum.map(& &1.text))}"
      end
    end

    test "hard split preserves every byte of a space-free body" do
      for body <- [String.duplicate("A", 10_000), String.duplicate("日本語", 5_000)] do
        chunks = Markdown.parse(body, "Test/Blob.md")

        assert length(chunks) > 1
        assert Enum.map_join(chunks, & &1.text) == body
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Non-semantic blobs (prod worker OOM, 2026-10-03)
  # ---------------------------------------------------------------------------

  describe "base64 blobs" do
    # An imported note inlined three images as `data:` URIs: 2.1 MB of base64,
    # ~1,000 of its 1,385 chunks. Each was embedded and keyword-indexed as if it
    # were prose. The stored note keeps its bytes; only what gets indexed
    # drops the blob.
    defp b64(bytes), do: Base.encode64(:crypto.strong_rand_bytes(div(bytes * 3, 4)))
    defp long_run?(text), do: Regex.match?(~r/[A-Za-z0-9+\/=_-]{100,}/, text)

    test "a data URI image indexes as the prose around it" do
      content =
        "# Trip\n\nIntro paragraph about the trip.\n\n![photo](data:image/png;base64," <>
          b64(200_000) <> ")\n\nClosing paragraph."

      chunks = Markdown.parse(content, "Trip.md")
      texts = Enum.map(chunks, & &1.text)

      refute Enum.any?(texts, &long_run?/1)
      assert Enum.any?(texts, &String.contains?(&1, "Intro paragraph about the trip."))
      assert Enum.any?(texts, &String.contains?(&1, "Closing paragraph."))
      assert length(chunks) <= 3
    end

    test "context_text drops the blob along with text" do
      content = "# N\n\n" <> b64(10_000) <> " tail words here"
      chunks = Markdown.parse(content, "N.md")

      assert Enum.any?(chunks, &String.contains?(&1.text, "tail words here"))

      for chunk <- chunks do
        refute long_run?(chunk.context_text)
        assert String.ends_with?(chunk.context_text, chunk.text)
      end
    end

    test "a long URL path with mixed case and digits is kept whole" do
      url =
        "https://github.com/engram-app/Engram/blob/0f3e4fa0c1b2d3e4f5a6b7c8d9e0f1a2b3c4d5e6/" <>
          "lib/engram_web/controllers/api/notes_controller.ex#L10"

      [chunk] = Markdown.parse("# Links\n\nSee " <> url <> " for the handler.", "Links.md")
      assert chunk.text =~ url
    end

    test "no fragment of a blob survives at a split boundary" do
      # "intro " + blob is cut into 2,048-byte pieces; sized so the blob's last
      # 44 characters land alone at the start of the final piece.
      blob = binary_part(b64(60_000), 0, 2_048 * 24 + 44)
      content = "# N\n\nintro " <> blob <> " outro words here"

      texts = Markdown.parse(content, "N.md") |> Enum.map(& &1.text)

      refute Enum.any?(texts, &String.contains?(&1, binary_part(blob, byte_size(blob) - 30, 30)))
      assert Enum.any?(texts, &String.contains?(&1, "outro words here"))
    end

    test "stripping a 2 MB image stays within a 40 MB heap" do
      # Deciding a run is encoded once counted letters with Regex.scan, a list
      # entry per match: ~760k for this image, +446 MB in the end-to-end repro.
      content = "# Pic\n\nbefore ![x](data:image/png;base64," <> b64(2_000_000) <> ") after"

      task =
        Task.async(fn ->
          Process.flag(:max_heap_size, %{
            size: div(40 * 1_048_576, 8),
            kill: true,
            error_logger: false
          })

          Markdown.parse(content, "Pic.md")
        end)

      Process.flag(:trap_exit, true)
      assert {:ok, chunks} = Task.yield(task, 60_000) || Task.shutdown(task)
      assert Enum.any?(chunks, &String.contains?(&1.text, "after"))
    end

    test "a long run of one letter is not mistaken for a blob" do
      run = String.duplicate("a", 300)
      [chunk] = Markdown.parse("# N\n\n" <> run, "N.md")
      assert chunk.text =~ run
    end

    test "a chunk that was nothing but a blob is dropped and positions stay contiguous" do
      content = "# A\n\nfirst\n\n## B\n\n" <> b64(5_000) <> "\n\n## C\n\nthird"
      chunks = Markdown.parse(content, "A.md")

      assert Enum.map(chunks, & &1.position) == Enum.to_list(0..(length(chunks) - 1))
      assert Enum.map(chunks, & &1.text) |> Enum.any?(&String.contains?(&1, "third"))
      refute Enum.any?(chunks, &long_run?(&1.text))
    end

    test "urls, hashes and identifiers are left alone" do
      content =
        "# Refs\n\nSee https://example.com/a/very/long/path?query=value&other=thing#frag " <>
          "sha256 " <> String.duplicate("ab12", 16) <> " and SomeVeryLongIdentifierName."

      [chunk] = Markdown.parse(content, "Refs.md")
      assert chunk.text =~ "https://example.com/a/very/long/path?query=value&other=thing#frag"
      assert chunk.text =~ String.duplicate("ab12", 16)
    end
  end
end
