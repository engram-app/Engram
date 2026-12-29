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
        {"a markdown link after a checkbox", ~s|a: "[ ] read [it](One.md)"|},
        {"a markdown link after a web link", ~s|a: "[a](https://x.com) then [b](One.md)"|},
        {"a markdown link after a footnote", ~s|a: "[1] see [b](One.md)"|},
        {"a markdown link that never closes", ~s|a: "[x](One.md"|},
        {"a link name over two lines", ~S|a: "[[One\nTwo]]"|},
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

  # Each value is read on its own: an open link or code mark in one never
  # reaches the next.
  test "a broken value does not hide the links after it" do
    for broken <- ["[x](One.md", "[x](One (a", "[[One", "[x", "[[`One", "[`x](One.md", "[x]: <y"] do
      text = block(~s|a: '#{broken}'\nb: '[y](Two.md)'\nc: "[[Three`s]]"\nd: "[[Four`]]"|)
      assert targets(text) == ["Two.md", "Three`s", "Four`"], broken
    end
  end

  describe "the work is bounded" do
    # What a small note can grow to: every alias repeats the whole list.
    test "links repeated by YAML aliases are parsed once" do
      list = Enum.map_join(1..300, "\n", &~s(  - "[[A#{&1}]]"))
      aliases = Enum.map_join(1..300, "\n", &"k#{&1}: *l")
      yaml = "l: &l\n" <> list <> "\n" <> aliases

      {links, calls} = parser_calls(fn -> extract(block(yaml) <> " [[B]]") end)

      # The properties in one call, the body in one.
      assert calls == 2
      assert length(links) <= Parser.max_links() + 1
      assert links |> Enum.uniq_by(& &1.target) |> length() == 301
    end

    test "many different links are parsed in one call, and capped" do
      max = Parser.max_links()
      item = &~s(  - "[[A#{&1}]]"\n)
      text = block("up:\n" <> Enum.map_join(1..(max + 5), &item.(rem(&1, max - 1))))

      {links, calls} = parser_calls(fn -> extract(text) end)

      assert calls == 2
      assert length(links) == max
    end

    test "a reader that cannot wait parses no slow and no huge properties" do
      list = fn n -> block("up:\n" <> Enum.map_join(1..n, "\n", &~s(  - "[[A#{&1}]]"))) end

      assert {:all, [_, _]} = CanvasLinks.extract_fast(list.(2), "N.md")

      for text <- [list.(3_000), block(~s(deep:\n  by: "[[A]]"))] do
        assert {:body, [%{target: "B"}]} = CanvasLinks.extract_fast(text <> " [[B]]", "N.md")
      end
    end

    defp parser_calls(fun) do
      mfa = {Engram.Native, :link_extract, 2}
      1 = :erlang.trace_pattern(mfa, true, [:local])
      test = self()
      tracer = spawn_link(fn -> count_calls(test, 0) end)
      :erlang.trace(test, true, [:call, {:tracer, tracer}])

      result =
        try do
          fun.()
        after
          :erlang.trace(test, false, [:call])
        end

      ref = :erlang.trace_delivered(test)
      assert_receive {:trace_delivered, _, ^ref}
      send(tracer, :done)
      assert_receive {:calls, calls}
      {result, calls}
    end

    defp count_calls(test, n) do
      receive do
        {:trace, ^test, :call, _} -> count_calls(test, n + 1)
        :done -> send(test, {:calls, n})
      end
    end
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
