defmodule Engram.MCP.GetNotesPagingTest do
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Notes}
  alias Engram.MCP.{Handlers, Page}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put(ctx, path, content) do
    {:ok, _} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )
  end

  defp get(ctx, args), do: Handlers.handle("read_notes", ctx.user, ctx.vault, args)

  defp walk(ctx, args, acc \\ []) do
    {:ok, text, %{"notes" => notes, "next_cursor" => next}} = get(ctx, args)
    if next, do: assert(text =~ next)
    acc = acc ++ [notes]
    if next, do: walk(ctx, Map.put(args, "cursor", next), acc), else: acc
  end

  defp long(n), do: Enum.map_join(1..n, "\n", &"## H#{&1}\n\n#{String.duplicate("word ", 100)}")

  test "a long note comes in parts that join to the note, none with a content_hash", ctx do
    content = "# Long\n\n" <> long(400)
    put(ctx, "L.md", content)

    pages = walk(ctx, %{"paths" => ["L.md"]})
    parts = List.flatten(pages)

    assert length(pages) > 1
    assert Enum.map_join(parts, & &1["content"]) == content
    assert Enum.all?(parts, &(byte_size(&1["content"]) <= Page.max_bytes()))
    assert Enum.all?(parts, &(&1["partial"] and is_nil(&1["content_hash"])))
    # Claude Code moves a reply over 50,000 characters to a file.
    assert Enum.all?(pages, &(String.length(Jason.encode!(&1)) < 48_000))
  end

  test "notes that fit a page are never cut, keep their hash, and come once in order", ctx do
    paths = for i <- 1..5, do: "N#{i}.md"
    for p <- paths, do: put(ctx, p, "# #{p}\n\n" <> long(60))

    pages = walk(ctx, %{"paths" => paths ++ ["gone.md"]})
    notes = List.flatten(pages)

    assert length(pages) > 1
    assert Enum.map(notes, & &1["path"]) == paths ++ ["gone.md"]
    assert Enum.all?(Enum.take(notes, 5), &(is_binary(&1["content_hash"]) and !&1["partial"]))
    assert List.last(notes)["found"] == false
  end

  test "an edit between two parts is refused", ctx do
    put(ctx, "L.md", long(400))
    {:ok, _, %{"next_cursor" => next}} = get(ctx, %{"paths" => ["L.md"]})
    put(ctx, "L.md", "changed\n" <> long(400))

    assert {:error, {:version_conflict, msg}} =
             get(ctx, %{"paths" => ["L.md"], "cursor" => next})

    assert msg =~ "start over"
  end

  test "a cursor is refused with other paths, instead of skipping notes", ctx do
    for p <- ~w(a.md b.md c.md), do: put(ctx, p, long(120))
    {:ok, _, %{"next_cursor" => next}} = get(ctx, %{"paths" => ["a.md", "b.md"]})

    assert {:error, {:invalid_arguments, _}} =
             get(ctx, %{"paths" => ["c.md", "a.md"], "cursor" => next})
  end

  # Parsing nested YAML costs about 20 ms per KB, and text replies drop it.
  test "a text reply does not parse the frontmatter", ctx do
    put(ctx, "f.md", "---\nstatus: done\n---\nbody\n")
    test = self()
    id = "fm-parse-#{System.unique_integer()}"

    :telemetry.attach(
      id,
      [:engram, :nif, :call, :stop],
      fn _, _, %{nif: nif}, _ -> if self() == test, do: send(test, {:nif, nif}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    args = %{"paths" => ["f.md"]}

    assert {:ok, _text} = Handlers.read_notes_wire(ctx.user, ctx.vault, args)
    refute_received {:nif, :frontmatter_parse}

    assert {:ok, _, %{"notes" => [%{"frontmatter" => %{"status" => "done"}}]}} =
             Handlers.read_notes_wire(ctx.user, ctx.vault, Map.put(args, "format", "json"))

    assert_received {:nif, :frontmatter_parse}
  end

  test "a made-up cursor is refused", ctx do
    put(ctx, "a.md", "x")

    assert {:error, {:invalid_arguments, _}} =
             get(ctx, %{"paths" => ["a.md"], "cursor" => "nope"})
  end

  test "an attachment path returns where to download it", ctx do
    {:ok, _} =
      Attachments.upsert_attachment(ctx.user, ctx.vault, %{
        "path" => "pic.png",
        "content_base64" => Base.encode64("x")
      })

    assert {:ok, text, %{"notes" => [n]}} = get(ctx, %{"paths" => ["pic.png"]})
    assert %{"found" => true, "attachment" => %{"url" => url, "method" => "GET"}} = n
    assert text =~ url
  end

  test "frontmatter comes parsed", ctx do
    put(ctx, "f.md", "---\nstatus: done\ntags:\n  - a\n---\nbody\n")

    assert {:ok, _, %{"notes" => [%{"frontmatter" => %{"status" => "done", "tags" => ["a"]}}]}} =
             get(ctx, %{"paths" => ["f.md"]})
  end
end
