defmodule Engram.Links.CanvasLinksTest do
  use ExUnit.Case, async: true

  alias Engram.Links.{CanvasLinks, Parser}

  defp board(nodes), do: Jason.encode!(%{"nodes" => nodes, "edges" => []})
  defp text(id, text), do: %{"id" => id, "type" => "text", "text" => text}

  test "text and file cards link, each at a position of its own" do
    links =
      [
        text("a", "[[One#H|x]] [two](Sub/Two.md)"),
        %{"id" => "b", "type" => "file", "file" => "Sub/Two.md", "subpath" => "#Part"},
        text("c", "[[One]]"),
        %{"id" => "d", "type" => "file", "file" => "img/p.png"},
        %{"id" => "e", "type" => "group", "label" => "[[No]]"},
        %{"id" => "f", "type" => "link", "url" => "https://example.com"}
      ]
      |> board()
      |> CanvasLinks.extract("B.canvas")

    assert Enum.map(links, &{&1.target, &1.anchor, &1.alias, &1.link_type, &1.form}) == [
             {"One", "H", "x", "wikilink", :wiki},
             {"Sub/Two.md", nil, "two", "wikilink", :markdown},
             {"Sub/Two.md", "Part", nil, "embed", :file},
             {"One", nil, nil, "wikilink", :wiki},
             {"img/p.png", nil, nil, "embed", :file}
           ]

    positions = Enum.map(links, & &1.position)
    assert positions == positions |> Enum.uniq() |> Enum.sort()
    assert hd(positions) >= 0
  end

  test "anything but a valid canvas is read as text" do
    for {text, path} <- [
          {"[[One]]", "N.md"},
          {"[[One]]", nil},
          {~s({"nodes":[{"type":"text","text":"[[One]]"}]}), "B.canvas"},
          {"[[One]] not json", "B.canvas"}
        ] do
      assert CanvasLinks.extract(text, path) == Parser.extract(text)
      assert [%{target: "One"}] = CanvasLinks.extract(text, path)
    end

    assert CanvasLinks.extract("", "B.canvas") == []
  end

  test "the links kept are capped over the whole board, new targets first" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :links, :truncated]])
    max = Parser.max_links()
    half = String.duplicate("[[A]] ", div(max, 2) + 1)

    links =
      [text("a", half), text("b", half), text("c", "[[A]] [[New]]")]
      |> board()
      |> CanvasLinks.extract("B.canvas")

    assert length(links) == max + 1
    assert List.last(links).target == "New"
    assert_received {[:engram, :links, :truncated], ^ref, %{count: 1}, _}
  end
end
