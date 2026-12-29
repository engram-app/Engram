defmodule Engram.Links.PropertyLinksTest do
  use ExUnit.Case, async: true

  alias Engram.Links.{CanvasLinks, Parser, PropertyLinks}

  defp extract(text), do: CanvasLinks.extract(text, "N.md")
  defp targets(text), do: text |> extract() |> Enum.map(& &1.target)
  defp block(yaml), do: "---\n" <> yaml <> "\n---\nbody"

  test "a property that is one link counts, in text, in a list and nested" do
    text = """
    ---
    up: "[[One#H|x]]"
    related:
      - "[[Two]]"
      - plain
      - "[three](Sub/My%20Three.md)"
    deep:
      by: "[[Four]]"
    ---
    [[Five]]
    """

    links = extract(text)

    assert Enum.map(links, &{&1.target, &1.anchor, &1.alias, &1.link_type, &1.form}) == [
             {"One", "H", "x", "wikilink", :wiki},
             {"Two", nil, nil, "wikilink", :wiki},
             {"Sub/My Three.md", nil, "three", "wikilink", :markdown},
             {"Four", nil, nil, "wikilink", :wiki},
             {"Five", nil, nil, "wikilink", :wiki}
           ]

    positions = Enum.map(links, & &1.position)
    assert positions == positions |> Enum.uniq() |> Enum.sort()

    # The body keeps its real offsets.
    assert List.last(links) == List.last(Parser.extract(text))
  end

  # Obsidian reads a property as a link only when the link is the whole value.
  for {what, yaml} <- [
        {"text around the link", ~s(a: "see [[One]] there")},
        {"text after the link", ~s(a: "[[One]] there")},
        {"two links", ~s(a: "[[One]] and [[Two]]")},
        {"a markdown link with text after it", ~s|a: "[x](One.md) and (more)"|},
        {"an embed", ~s(a: "![[One]]")},
        {"a markdown image", ~s|a: "![x](One.png)"|},
        {"a web address", ~s|a: "[x](https://example.com)"|},
        {"unquoted, which is a list in YAML", "a: [[One]]"},
        {"a comment", ~s(a: b # "[[One]]")},
        {"a property name", ~s("[[One]]": b)},
        {"a nested name", ~s(a:\n  "[[One]]": b)},
        {"quotes inside a text", ~S(a: 'say "[[One]]" now')},
        {"a block that is not YAML", ~s(a: "[[One]]"\n b: [)}
      ] do
    test "no link: #{what}" do
      assert targets(block(unquote(yaml))) == []
    end
  end

  test "a note without properties reads as before" do
    for text <- ["", "[[One]]", "---\n[[One]]", "\uFEFF---\na: \"[[One]]\"\n---\n[[Two]]"] do
      assert extract(text) == Parser.extract(text)
    end
  end

  test "the cap covers properties and body together" do
    max = Parser.max_links()
    text = block(~s(up: "[[Up]]")) <> String.duplicate("[[A]] ", max) <> "[[New]]"

    links = extract(text)
    assert length(links) == max + 1
    assert hd(links).target == "Up"
    assert List.last(links).target == "New"
  end

  test "a list repeated by YAML aliases never takes a body link's position" do
    aliases = Enum.map_join(1..60, "\n", &"k#{&1}: *l")
    list = Enum.map_join(1..40, "\n", fn _ -> ~s(  - "[[A]]") end)
    text = block("l: &l\n" <> list <> "\n" <> aliases) <> " [[B]]"

    positions = text |> extract() |> Enum.map(& &1.position)
    assert positions == Enum.uniq(positions)
    assert "B" in targets(text)
  end

  describe "splice/2" do
    defp respell(json, new) do
      values = %{"k" => json}

      edits =
        for link <- PropertyLinks.occurrences({["k"], values, %{}}) do
          %{field: link.field, rel_start: link.target_start, len: link.target_len, new: new}
        end

      PropertyLinks.splice(edits)
    end

    test "changes the target and no other byte of the value" do
      json = ~S({"a":1.50, "b":[1e3,"\u00e9 \"[[Old]]\"","[[Old#H|sh\"own]]"],"[[Old]]":true})

      assert respell(json, ~S(New "é" \ one)) == [
               {"k",
                ~S({"a":1.50, "b":[1e3,"\u00e9 \"[[Old]]\"","[[New \"é\" \\ one#H|sh\"own]]"],"[[Old]]":true})}
             ]
    end

    test "changes every link of a list" do
      assert respell(~S(["[[Old]]","é","[[Old|𝄞]]"]), "N") == [{"k", ~S(["[[N]]","é","[[N|𝄞]]"])}]
    end
  end

  test "a value a client stored in another form, or a property kept as text, has no links" do
    order = ["a", "b", "c", "gone"]
    values = %{"a" => 1.5, "b" => ~s("[[One]]"), "c" => "not json [[", "hidden" => ~s("[[Two]]")}

    assert PropertyLinks.occurrences({order, values, %{"b" => "b: x"}}) == []
  end
end
