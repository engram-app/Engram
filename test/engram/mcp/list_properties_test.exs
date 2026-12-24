defmodule Engram.MCP.ListPropertiesTest do
  use Engram.DataCase, async: false

  alias Engram.MCP.{Handlers, Page, Tools}
  alias Engram.Notes

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put_tags(ctx, path, tags) do
    yaml = Enum.map_join(tags, &"  - #{&1}\n")
    content = "---\ntags:\n#{yaml}---\nx\n"

    {:ok, _} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )
  end

  defp list(ctx, args), do: Handlers.handle("list_properties", ctx.user, ctx.vault, args)

  defp walk(ctx, args \\ %{}, pages \\ []) do
    {:ok, text, %{"tags" => tags, "next_cursor" => next} = payload} = list(ctx, args)
    {:ok, tool} = Tools.get("list_properties")
    assert {:ok, _} = JSV.validate(payload, JSV.build!(tool.outputSchema))
    assert byte_size(text) + byte_size(Jason.encode!(payload)) < Page.max_bytes() + 1_000
    pages = pages ++ [Enum.map(tags, & &1["name"])]
    if next, do: walk(ctx, %{"cursor" => next}, pages), else: pages
  end

  test "an empty vault says so", ctx do
    assert {:ok, "No tags or fields found.",
            %{"tags" => [], "fields" => [], "next_cursor" => nil}} =
             list(ctx, %{})
  end

  test "following cursors lists every tag once, each page within the cap", ctx do
    names = for i <- 1..900, do: "t#{i}-" <> String.duplicate("x", 50)

    for {tags, i} <- names |> Enum.chunk_every(300) |> Enum.with_index(),
        do: put_tags(ctx, "N#{i}.md", tags)

    pages = walk(ctx)
    assert length(pages) > 1
    assert pages |> List.flatten() |> Enum.sort() == Enum.sort(names)
  end

  test "a made-up cursor is refused", ctx do
    assert {:error, {:invalid_arguments, _}} = list(ctx, %{"cursor" => "nope"})
  end
end
