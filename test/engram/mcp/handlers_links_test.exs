defmodule Engram.MCP.HandlersLinksTest do
  use Engram.DataCase, async: true

  alias Engram.Links
  alias Engram.Links.Parser
  alias Engram.MCP.Handlers
  alias Engram.Notes

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    %{user: user, a: insert(:vault, user: user), b: insert(:vault, user: user)}
  end

  # Upsert every note first, then extract links, so resolution does not depend
  # on creation order or on the async indexing job.
  defp seed(user, vault, notes) do
    saved =
      for {path, content} <- notes do
        {:ok, note} =
          Notes.upsert_note(user, vault, %{"path" => path, "content" => content, "mtime" => 1.0},
            actor: "api"
          )

        {note, content}
      end

    for {note, content} <- saved,
        do: :ok = Links.replace_links(user, vault, note.id, Parser.extract(content))

    :ok
  end

  defp get(u, v, args),
    do: Handlers.handle("read_notes", u, v, Map.put(args, "include_links", true))

  test "found notes carry backlinks, outgoing and unresolved; a miss carries none", %{
    user: u,
    a: a
  } do
    seed(u, a, [
      {"Target.md", "# T\n\nsee [[Source]] and [[Ghost]] and [[Ghost]]"},
      {"Source.md", "see [[Target]] twice [[Target]]"}
    ])

    assert {:ok, text, %{"notes" => [t, missing]}} =
             get(u, a, %{"paths" => ["Target.md", "Nope.md"]})

    assert t["backlinks"] == ["Source.md"]
    assert t["outgoing"] == ["Source.md"]
    assert t["unresolved"] == ["Ghost"]
    assert t["links_truncated"] == false
    assert missing == %{"path" => "Nope.md", "found" => false}
    assert text =~ "Backlinks: Source.md"
    assert text =~ "Unresolved: Ghost"
    refute text =~ "more"
  end

  # A fixed number of link reads for the whole call, not a few per note: an
  # over-budget note or a miss gets no links, but the found notes still see
  # each other (and the over-budget note as a backlink source).
  test "links for several notes come from one batched read each", %{user: u, a: a} do
    big = "[[A]] " <> String.duplicate("x", Engram.MCP.Page.max_bytes())

    seed(u, a, [
      {"A.md", "see [[B]]"},
      {"B.md", "see [[A]] and [[Ghost]]"},
      {"Big.md", big}
    ])

    link_reads = fn fun ->
      Engram.TenantQueryCounter.count_matching_queries(fun, &(&1 =~ ~s("note_links")))
    end

    paths = ["A.md", "B.md", "Big.md", "Nope.md"]
    queries = link_reads.(fn -> send(self(), {:got, get(u, a, %{"paths" => paths})}) end)
    assert_received {:got, {:ok, _text, %{"notes" => [na, nb], "next_cursor" => next}}}

    # 2, still independent of the note count: the target keys incoming edges
    # use (so backlinks only verify spellings a link uses, #2175 delta check),
    # and the incoming edges themselves. Outgoing links are parsed from the
    # returned text, so they read no `note_links` row.
    assert length(queries) == 2, "expected 2 link reads, got:\n#{Enum.join(queries, "\n")}"

    assert Enum.sort(na["backlinks"]) == ["B.md", "Big.md"]
    assert na["outgoing"] == ["B.md"]
    assert na["unresolved"] == []
    assert nb["backlinks"] == ["A.md"]
    assert nb["outgoing"] == ["A.md"]
    assert nb["unresolved"] == ["Ghost"]
    assert is_binary(next)
  end

  # An edge resolved to an attachment was in neither "outgoing" (note paths)
  # nor "unresolved" (it is not dangling): it vanished. It gets its own list,
  # because read_notes cannot read an attachment path.
  test "attachment links are listed under attachments, not outgoing", %{user: u, a: a} do
    Engram.Fixtures.insert_attachment!(u, a, %{path: "img/pic.png"})

    seed(u, a, [
      {"Other.md", "# o"},
      {"Source.md",
       "[[pic.png]] ![[pic.png]] | ![[pic.png\\|200]] | [[Other]] ![[nope.png]] [[Ghost]]"}
    ])

    assert {:ok, text, %{"notes" => [s]}} = get(u, a, %{"paths" => ["Source.md"]})
    assert s["outgoing"] == ["Other.md"]
    assert s["attachments"] == ["img/pic.png"]
    # A dangling attachment link stays unresolved.
    assert s["unresolved"] == ["nope.png", "Ghost"]
    assert s["links_truncated"] == false
    assert text =~ "Links to: Other.md"
    assert text =~ "Attachments: img/pic.png"
  end

  test "attachments past the cap are truncated with an exact count", %{user: u, a: a} do
    for p <- ["a.png", "b.png", "c.png"], do: Engram.Fixtures.insert_attachment!(u, a, %{path: p})
    seed(u, a, [{"Source.md", "![[a.png]] ![[b.png]] ![[c.png]]"}])
    {:ok, note} = Notes.get_note(u, a, "Source.md")

    {links, truncation} = Handlers.links_payload(u, note, 2)
    assert links["attachments"] == ["a.png", "b.png"]
    assert links["links_truncated"] == true
    assert Handlers.format_links(links, truncation) =~ "Attachments: a.png, b.png, and 1 more"
  end

  # Pins current behavior. An anchor never decides resolution: a link to a
  # heading or block the target lacks still resolves to the note and is not
  # flagged, as in Obsidian (the file resolves; only navigation misses).
  test "anchors never affect resolution, even to a heading that does not exist",
       %{user: u, a: a} do
    seed(u, a, [
      {"Other.md", "# Real\n\ntext ^blk"},
      {"Source.md",
       "[[Other#Nope]] [[Other#^gone]] [[Other#Real#Sub]] | [[Other#Nope\\|x]] | [[Other#^blk\\|b]] |"}
    ])

    assert {:ok, _, %{"notes" => [s]}} = get(u, a, %{"paths" => ["Source.md"]})
    assert s["outgoing"] == ["Other.md"]
    assert s["unresolved"] == []
    assert s["links_truncated"] == false
  end

  # The user-feedback bug: right after an edit, outgoing links came from
  # `note_links` rows the ExtractNoteLinks job had not rewritten yet (2-60 s).
  # Here the job never runs, so the stored rows stay at the old text.
  test "outgoing links follow an edit before the extract job runs", %{user: u, a: a} do
    seed(u, a, [{"Old.md", "o"}, {"New.md", "n"}, {"Source.md", "see [[Old]]"}])

    {:ok, _} =
      Notes.upsert_note(
        u,
        a,
        %{"path" => "Source.md", "content" => "see [[New]] [[Gone]]", "mtime" => 2.0},
        actor: "api"
      )

    assert {:ok, text, %{"notes" => [s]}} = get(u, a, %{"paths" => ["Source.md"]})
    assert s["content"] =~ "[[New]]"
    assert s["outgoing"] == ["New.md"]
    assert s["unresolved"] == ["Gone"]
    assert text =~ "New.md"
  end

  # read_notes parses the returned text; `links_payload/3` reads the stored
  # rows by id. On a converged note every list, attachments included, matches.
  test "read-time links list attachments exactly as the stored rows do", %{user: u, a: a} do
    for p <- ["img/pic.png", "doc.pdf"], do: Engram.Fixtures.insert_attachment!(u, a, %{path: p})

    seed(u, a, [
      {"Other.md", "# o"},
      {"Source.md", "![[pic.png]] [[doc.pdf]] | ![[pic.png\\|200]] | [[Other]] ![[nope.png]]"}
    ])

    {:ok, note} = Notes.get_note(u, a, "Source.md")
    {stored, _} = Handlers.links_payload(u, note)

    assert {:ok, _, %{"notes" => [s]}} = get(u, a, %{"paths" => ["Source.md"]})
    assert stored["attachments"] == ["img/pic.png", "doc.pdf"]

    for key <- ~w(outgoing attachments unresolved links_truncated),
        do: assert(s[key] == stored[key], key)
  end

  # A section's text is part of the note: its outgoing links stay the note's.
  test "a canvas read lists its file cards and its text cards' links", %{user: u, a: a} do
    board =
      Jason.encode!(%{
        "nodes" => [
          %{"id" => "f", "type" => "file", "file" => "Notes/Target.md"},
          %{"id" => "t", "type" => "text", "text" => "[[Source]]"},
          %{"id" => "g", "type" => "group", "label" => "[[Label]]"}
        ],
        "edges" => []
      })

    seed(u, a, [{"Notes/Target.md", "# T"}, {"Source.md", "# S"}, {"B.canvas", board}])

    assert {:ok, _text, %{"notes" => [canvas]}} = get(u, a, %{"paths" => ["B.canvas"]})
    assert Enum.sort(canvas["outgoing"]) == ["Notes/Target.md", "Source.md"]
    assert canvas["unresolved"] == []
  end

  test "a section read keeps the whole note's outgoing links", %{user: u, a: a} do
    seed(u, a, [{"X.md", "x"}, {"Y.md", "y"}, {"Source.md", "## A\n[[X]]\n\n## B\n[[Y]]\n"}])

    assert {:ok, _, %{"notes" => [s]}} =
             get(u, a, %{"paths" => ["Source.md"], "section" => "A"})

    refute s["content"] =~ "[[Y]]"
    assert Enum.sort(s["outgoing"]) == ["X.md", "Y.md"]
  end

  # Review Focus 4
  test "links never cross vaults", %{user: u, a: a, b: b} do
    seed(u, a, [{"Target.md", "# T"}])
    seed(u, b, [{"Source.md", "see [[Target]]"}])

    assert {:ok, _, %{"notes" => [t]}} = get(u, a, %{"paths" => ["Target.md"]})
    assert t["backlinks"] == []

    assert {:ok, _, %{"notes" => [s]}} = get(u, b, %{"paths" => ["Source.md"]})
    assert s["outgoing"] == []
    assert s["unresolved"] == ["Target"]
  end

  test "composes with outline and section", %{user: u, a: a} do
    seed(u, a, [{"Target.md", "# T\n\n## Part\n\nx"}, {"Source.md", "[[Target]]"}])

    assert {:ok, _, %{"notes" => [o]}} = get(u, a, %{"paths" => ["Target.md"], "outline" => true})
    assert o["backlinks"] == ["Source.md"]
    refute Map.has_key?(o, "content")

    assert {:ok, _, %{"notes" => [s]}} =
             get(u, a, %{"paths" => ["Target.md"], "section" => "Part"})

    assert s["backlinks"] == ["Source.md"]
    assert s["content"] =~ "## Part"
  end

  test "without the flag, or with null, the payload has no link keys", %{user: u, a: a} do
    seed(u, a, [{"A.md", "a"}])

    for args <- [%{"paths" => ["A.md"]}, %{"paths" => ["A.md"], "include_links" => nil}] do
      {:ok, _, %{"notes" => [n]}} = Handlers.handle("read_notes", u, a, args)
      refute Map.has_key?(n, "backlinks")
      refute Map.has_key?(n, "outgoing")
      refute Map.has_key?(n, "links_truncated")
    end
  end

  # Exercises the exact cap/format logic outgoing and backlinks also use
  # (cap/2 + suffixed/2 in handlers.ex): dedup, slice to the limit, and
  # report an exact overage count in both structuredContent and text.
  # Unresolved needs no real target notes (they're dangling by definition),
  # so this reaches Links.backlinks_limit() (200) with a single seeded note
  # instead of the 200+ real notes a backlinks- or outgoing-specific version
  # of this test would need.
  test "unresolved links past the cap are truncated with an exact count", %{user: u, a: a} do
    limit = Links.backlinks_limit()
    targets = for n <- 1..(limit + 1), do: "[[Ghost#{n}]]"
    seed(u, a, [{"Target.md", Enum.join(targets, " ")}])

    assert {:ok, text, %{"notes" => [t]}} = get(u, a, %{"paths" => ["Target.md"]})
    assert length(t["unresolved"]) == limit
    assert t["links_truncated"] == true
    assert text =~ "Unresolved: Ghost1, "
    assert text =~ ", and 1 more"
  end

  # User feedback 2026-10-24: `[[Folder/Note]]` came back as a same-named
  # note in another folder. Obsidian semantics: a folder-qualified link
  # names that path (or a path ending in it); only a bare name falls back
  # to the shortest same-named note.
  describe "folder-qualified wikilinks" do
    test "[[Folder/Note]] resolves to Folder/Note.md, not a shorter same-named note",
         %{user: u, a: a} do
      seed(u, a, [
        {"Folder/Note.md", "in folder"},
        {"Ot/Note.md", "shorter path, same name"},
        {"Source.md", "see [[Folder/Note]]"}
      ])

      assert {:ok, _, %{"notes" => [src, folder, other]}} =
               get(u, a, %{"paths" => ["Source.md", "Folder/Note.md", "Ot/Note.md"]})

      assert src["outgoing"] == ["Folder/Note.md"]
      assert src["unresolved"] == []
      assert folder["backlinks"] == ["Source.md"]
      assert other["backlinks"] == []
    end

    test "a qualified link matches a path that ends with it, as Obsidian does",
         %{user: u, a: a} do
      seed(u, a, [
        {"Projects/Folder/Note.md", "nested"},
        {"Note.md", "root, same name"},
        {"Source.md", "see [[Folder/Note]]"}
      ])

      assert {:ok, _, %{"notes" => [src, nested, root]}} =
               get(u, a, %{"paths" => ["Source.md", "Projects/Folder/Note.md", "Note.md"]})

      assert src["outgoing"] == ["Projects/Folder/Note.md"]
      assert nested["backlinks"] == ["Source.md"]
      assert root["backlinks"] == []
    end

    test "a qualified link to a missing path stays unresolved when the name exists elsewhere",
         %{user: u, a: a} do
      seed(u, a, [
        {"Ot/Note.md", "same name, other folder"},
        {"Source.md", "see [[Folder/Note]]"}
      ])

      assert {:ok, _, %{"notes" => [src, other]}} =
               get(u, a, %{"paths" => ["Source.md", "Ot/Note.md"]})

      assert src["outgoing"] == []
      assert src["unresolved"] == ["Folder/Note"]
      assert other["backlinks"] == []
    end

    # Adversarial review of #2175: read one at a time, each note's backlink
    # check saw only its own row, so the suffix matched both and one link was
    # credited to two notes.
    test "a suffix link is a backlink of exactly one note, read one at a time",
         %{user: u, a: a} do
      # The root Note.md is what hides a/y/Note.md: the keyed lookup fetches
      # only the shortest same-named rows, and that is Note.md alone.
      seed(u, a, [
        {"Note.md", "root"},
        {"a/y/Note.md", "first"},
        {"x/y/Note.md", "second"},
        {"Source.md", "see [[y/Note]]"}
      ])

      backlinks = fn path ->
        {:ok, _, %{"notes" => [n]}} = get(u, a, %{"paths" => [path]})
        n["backlinks"]
      end

      assert backlinks.("a/y/Note.md") == ["Source.md"]
      assert backlinks.("x/y/Note.md") == []
    end

    # Second delta review of #2175: an exact hit in the attachments table,
    # which an extensionless link tries SECOND, settled the lookup before the
    # notes table's full set was fetched, so the link bound to the attachment.
    test "a note suffix match beats an extensionless attachment at the exact path",
         %{user: u, a: a} do
      seed(u, a, [
        {"Note.md", "root, hides the nested note from the shortest-row lookup"},
        {"x/y/Note.md", "nested"},
        {"Source.md", "see [[y/Note]]"}
      ])

      Engram.Fixtures.insert_attachment!(u, a, %{path: "y/Note"})

      assert {:ok, _, %{"notes" => [src]}} = get(u, a, %{"paths" => ["Source.md"]})
      assert src["outgoing"] == ["x/y/Note.md"]
    end

    # Delta check of #2175: verifying a deep note's tail spelling (`b/note`)
    # fetched and decrypted EVERY same-named row (733 for the `index.md` hub)
    # on each backlinks read, even when no link uses that spelling.
    test "backlinks of a deep note skip the full same-name fetch when no link needs it",
         %{user: u, a: a} do
      seed(u, a, [
        {"Note.md", "root"},
        {"a/b/Note.md", "deep"},
        {"Source.md", "see [[Note]]"}
      ])

      # The full fetch's own shape (`fetch_candidates_by_hmac/5`): the
      # candidate union tags rows `$1::integer` first, and the note and name
      # reads select other columns.
      full_fetch? = &(&1 =~ ~s(SELECT n0."id", n0."basename_hmac", n0."path_ciphertext"))

      queries =
        Engram.TenantQueryCounter.count_matching_queries(
          fn -> get(u, a, %{"paths" => ["a/b/Note.md"]}) end,
          full_fetch?
        )

      assert queries == [], "unexpected full fetch:\n#{Enum.join(queries, "\n")}"

      # Release O: a note's candidates are every live note of its basename,
      # read in the candidate union itself, so even a link that uses the tail
      # spelling sends no second fetch of the notes.
      seed(u, a, [{"Other.md", "see [[b/Note]]"}])

      assert [] =
               Engram.TenantQueryCounter.count_matching_queries(
                 fn -> get(u, a, %{"paths" => ["a/b/Note.md"]}) end,
                 full_fetch?
               )
    end

    test "a bare name still takes the shortest same-named note", %{user: u, a: a} do
      seed(u, a, [
        {"Deep/Folder/Note.md", "long"},
        {"Ot/Note.md", "short"},
        {"Source.md", "see [[Note]]"}
      ])

      assert {:ok, _, %{"notes" => [src]}} = get(u, a, %{"paths" => ["Source.md"]})
      assert src["outgoing"] == ["Ot/Note.md"]
    end
  end
end
