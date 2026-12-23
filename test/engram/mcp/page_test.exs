defmodule Engram.MCP.PageTest do
  use ExUnit.Case, async: true

  alias Engram.MCP.Page

  defp walk(items, cursor \\ nil, pages \\ []) do
    {:ok, offset} = Page.decode(cursor)
    {page, next} = Page.take(items, offset, & &1)
    pages = [page | pages]
    if next, do: walk(items, next, pages), else: Enum.reverse(pages)
  end

  test "following cursors returns every item once, each page within the cap" do
    items = for i <- 1..50, do: 5_000 + i
    pages = walk(items)
    assert List.flatten(pages) == items
    assert length(pages) > 1
    assert Enum.all?(pages, &(Enum.sum(&1) <= Page.max_bytes()))
  end

  test "an item over the cap comes alone instead of stopping the walk" do
    big = Page.max_bytes() * 2
    assert walk([10, big, 10]) == [[10], [big], [10]]
  end

  test "nothing to page has no cursor, and a made-up cursor is refused" do
    assert {[], nil} = Page.take([], 0, & &1)
    for bad <- ["x", "", Base.url_encode64("p1:-1"), 7], do: assert(:error = Page.decode(bad))
  end
end
