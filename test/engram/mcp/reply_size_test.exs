defmodule Engram.MCP.ReplySizeTest do
  @moduledoc """
  Claude Code moves a tool result over 50,000 characters to a file and shows
  the model 2 KB of it. It counts the text block or `structuredContent`,
  whichever it reads, so both halves of every page must stay under that.
  """
  use Engram.DataCase, async: true

  alias Engram.{Attachments, Fixtures, Links, Notes}
  alias Engram.Links.Parser
  alias Engram.MCP.Handlers

  @cutoff 50_000

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp put(ctx, path, content) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )

    note
  end

  defp call(ctx, tool, args) do
    {:ok, text, reply} = Handlers.handle(tool, ctx.user, ctx.vault, args)
    assert_fits(text, reply)
    reply
  end

  defp assert_fits(text, reply) do
    assert String.length(text) < @cutoff
    assert String.length(Jason.encode!(reply)) < @cutoff
  end

  defp walk(ctx, tool, args) do
    reply = call(ctx, tool, args)
    next = reply["next_cursor"]
    [reply | if(next, do: walk(ctx, tool, Map.put(args, "cursor", next)), else: [])]
  end

  describe "list_folder pages" do
    defp pad, do: String.duplicate("long name ", 18)

    defp attach(ctx, names, opts \\ [placed: true]),
      do: Fixtures.insert_attachments!(ctx.user, ctx.vault, for(n <- names, do: %{path: n}), opts)

    test "an attachment removed between pages does not hide another", ctx do
      names = for i <- 1..150, do: "Pics/#{pad()}#{i}.png"
      attach(ctx, names)

      first = call(ctx, "list_folder", %{"folder" => "Pics"})
      seen = Enum.map(first["attachments"], & &1["path"])
      assert length(seen) in 10..149

      :ok = Attachments.delete_attachment(ctx.user, ctx.vault, hd(seen))

      rest =
        walk(ctx, "list_folder", %{"folder" => "Pics", "cursor" => first["next_cursor"]})
        |> Enum.flat_map(& &1["attachments"])
        |> Enum.map(& &1["path"])

      assert Enum.sort(seen ++ rest) == Enum.sort(names)
    end

    test "a subfolder added between pages does not repeat another", ctx do
      folders = for i <- 1..150, do: "Top/#{pad()}#{i}"

      for c <- Enum.chunk_every(folders, 50),
          do: Engram.Folders.create_markers(ctx.user, ctx.vault, c)

      first = call(ctx, "list_folder", %{"folder" => "Top"})
      Engram.Folders.create_markers(ctx.user, ctx.vault, ["Top/0 first"])
      rest = walk(ctx, "list_folder", %{"folder" => "Top", "cursor" => first["next_cursor"]})

      listed = for r <- [first | rest], f <- r["folders"], do: f["folder"]
      assert Enum.sort(listed -- ["Top/0 first"]) == Enum.sort(folders)
    end

    test "a page reads its own attachments, not the folder", ctx do
      names = for i <- 1..7, do: "P/#{i}.png"
      attach(ctx, Enum.take(names, 5))
      # No folder reference: found by its path, beside the placed ones.
      attach(ctx, Enum.drop(names, 5), [])
      attach(ctx, ["Other/x.png"])

      walk = fn walk, after_id ->
        {:ok, atts, resume} =
          Attachments.list_in_folder_page(ctx.user, ctx.vault, "P", after_id, 2)

        [Enum.map(atts, & &1.path) | if(resume, do: walk.(walk, resume), else: [])]
      end

      pages = walk.(walk, nil)
      # Two placed ones, plus the unplaced ones that sort among them.
      assert length(hd(pages)) in 2..4
      assert pages |> List.flatten() |> Enum.sort() == names
    end

    test "a cursor is refused in another folder, vault or user, or with recursive changed", ctx do
      attach(ctx, for(i <- 1..150, do: "Pics/#{pad()}#{i}.png"))
      args = %{"folder" => "Pics"}
      args = Map.put(args, "cursor", call(ctx, "list_folder", args)["next_cursor"])
      other = insert(:vault, user: ctx.user)
      {:ok, stranger} = Fixtures.user_with_dek_fixture()

      for {user, vault, args} <- [
            {ctx.user, ctx.vault, %{args | "folder" => "Else"}},
            {ctx.user, ctx.vault, Map.put(args, "recursive", true)},
            {ctx.user, other, args},
            {stranger, insert(:vault, user: stranger), args}
          ],
          do:
            assert(
              {:error, "Invalid cursor" <> _} = Handlers.handle("list_folder", user, vault, args)
            )
    end
  end

  describe "search_notes" do
    defp hits(text, extra \\ %{}) do
      for i <- 1..20,
          do: Map.merge(%{score: 0.9, source_path: "N#{i}.md", text: text, title: "N"}, extra)
    end

    test "20 hits with long paths, headings and tags fit, each around its match" do
      text = String.duplicate("filler \"words\"\n", 200) <> "the zebra protocol"

      extra = %{
        source_path: String.duplicate("deep folder/", 25) <> "n.md",
        heading_path: String.duplicate("Heading > ", 20),
        tags: for(i <- 1..40, do: "project/area-#{i}")
      }

      {:ok, text, reply} = Handlers.render_search({:ok, hits(text, extra)}, %{}, "zebra")
      assert_fits(text, reply)
      assert length(reply["results"]) == 20
      assert Enum.all?(reply["results"], &(&1["text"] =~ "zebra"))
    end

    # Claude Code also cuts at 25,000 tokens, and a Chinese character is about
    # one, three bytes: 20 windows of 1,500 are 30,000.
    test "text in a dense script is held to the byte cap" do
      {:ok, _text, reply} =
        Handlers.render_search({:ok, hits(String.duplicate("知识", 700))}, %{}, "x")

      assert length(reply["results"]) == 20
      assert byte_size(Jason.encode!(reply)) < @cutoff
    end

    test "recent notes with hundreds of tags fit", ctx do
      tags = Enum.map_join(1..300, " ", &"#area/topic-#{&1}")
      for i <- 1..20, do: put(ctx, "R#{i}.md", tags)
      assert [_ | _] = call(ctx, "search_notes", %{"limit" => 20})["results"]
    end
  end

  describe "read_notes" do
    test "20 notes with long paths fit, headers counted", ctx do
      dir = String.duplicate("a long folder name/", 12)
      paths = for i <- 1..20, do: "#{dir}note #{i}.md"
      for p <- paths, do: put(ctx, p, String.duplicate("word ", 390))

      notes = walk(ctx, "read_notes", %{"paths" => paths}) |> Enum.flat_map(& &1["notes"])
      assert Enum.map(notes, & &1["path"]) == paths
      assert Enum.all?(notes, &is_binary(&1["content_hash"]))
    end

    test "download addresses are counted beside note text", ctx do
      files = for i <- 1..19, do: "Files/picture #{i}.png"

      Fixtures.insert_attachments!(ctx.user, ctx.vault, for(f <- files, do: %{path: f}),
        placed: true
      )

      put(ctx, "big.md", String.duplicate("word ", 7_900))
      paths = files ++ ["big.md"]

      notes = walk(ctx, "read_notes", %{"paths" => paths}) |> Enum.flat_map(& &1["notes"])
      assert Enum.map(notes, & &1["path"]) == paths
      assert Enum.all?(notes, & &1["found"])
    end

    test "a long outline comes in parts, each heading once", ctx do
      put(ctx, "log.md", Enum.map_join(1..3_000, "\n", &"## Entry number #{&1}"))
      pages = walk(ctx, "read_notes", %{"paths" => ["log.md"], "outline" => true})

      assert length(pages) > 1
      headings = for p <- pages, n <- p["notes"], h <- n["outline"], do: h["heading"]
      assert headings == for(i <- 1..3_000, do: "Entry number #{i}")
    end

    test "the links of a hub note fit and say they were cut", ctx do
      dir = String.duplicate("a long folder name/", 10)
      links = Enum.map_join(1..200, "\n", &"[[#{dir}target #{&1}]]")
      content = links <> "\n" <> String.duplicate("word ", 200)
      note = put(ctx, "hub.md", content)
      :ok = Links.replace_links(ctx.user, ctx.vault, note.id, Parser.extract(content))

      args = %{"paths" => ["hub.md"], "include_links" => true, "section" => nil}
      parts = walk(ctx, "read_notes", args) |> Enum.flat_map(& &1["notes"])
      assert %{"links_truncated" => true, "unresolved" => [_ | _]} = hd(parts)
      assert Enum.map_join(parts, & &1["content"]) == content
    end
  end
end
