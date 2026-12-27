defmodule Engram.Notes.DriftReasonTest do
  use ExUnit.Case, async: true

  alias Engram.Notes.{CanvasCodec, CrdtBridge, DriftReason}

  defp state(json) do
    doc = CrdtBridge.new_doc()
    :ok = CanvasCodec.seed_into(doc, json)
    CanvasCodec.project(doc)
  end

  defp board(ids, opts \\ []) do
    nodes = Enum.map(ids, &%{"id" => &1, "type" => "text", "text" => "SECRET #{&1}", "x" => 200})
    Jason.encode!(Map.merge(%{"nodes" => nodes, "edges" => []}, Map.new(opts)))
  end

  defp canvas(derived, stored), do: DriftReason.of(derived, stored, :canvas)
  defp text(derived, stored), do: DriftReason.of(derived, stored, :text)

  describe "canvas" do
    test "the same data in other JSON is not at risk" do
      json = board(["n2", "n1"])
      floats = String.replace(json, "200", "200.0")

      for stored <- [json, floats],
          do: assert(%{drift_reason: :format_only, at_risk: false} = canvas(state(json), stored))
    end

    test "a value the state cannot hold as written" do
      twice = ~s({"nodes":[{"id":"n1","text":"SECRET","text":"b"}],"edges":[]})
      assert %{drift_reason: :repeated_key, at_risk: true} = canvas(state(twice), twice)
      long = ~s({"nodes":[{"id":"n1","x":9007199254740993}],"edges":[]})
      assert %{drift_reason: :number_precision, at_risk: true} = canvas(state(long), long)
    end

    test "a stored body that was never written" do
      assert %{drift_reason: :body_never_written, nodes_state: 2, nodes_body: 0, body_bytes: 0} =
               canvas(state(board(["n1", "n2"])), "")
    end

    test "cards only the stored body holds, beside keys or nothing" do
      for state <- [
            ~s({"nodes":[],"edges":[]}),
            ~s({"metadata":{"v":1},"nodes":[],"edges":[]})
          ] do
        diagnosis = canvas(state(state), board(["n1", "n2"]))
        assert %{drift_reason: :board_only_in_body, only_in_body: 2, nodes_state: 0} = diagnosis
        assert diagnosis.keys_only == (state =~ "metadata")
      end
    end

    test "some cards or edges on one side only" do
      both = state(board(["n1", "n2"]))
      assert %{drift_reason: :cards_only_in_state, only_in_state: 1} = canvas(both, board(["n1"]))

      assert %{drift_reason: :cards_only_in_body, only_in_body: 1, only_in_state: 1} =
               canvas(both, board(["n1", "n3"]))

      # An edge may carry a node's id.
      edge = %{"id" => "n1", "fromNode" => "n1", "toNode" => "n2"}

      assert %{drift_reason: :cards_only_in_body, only_in_body: 1, edges_body: 1, edges_state: 0} =
               canvas(both, board(["n1", "n2"], [{"edges", [edge]}]))
    end

    test "a repeated id whose first card the state dropped" do
      twins =
        ~s({"nodes":[{"id":"n1","text":"SECRET"},{"id":"n1","text":"SECRET 2"}],"edges":[]})

      assert %{drift_reason: :repeated_card_id, nodes_state: 1, nodes_body: 2} =
               canvas(state(twins), twins)

      same = ~s({"nodes":[{"id":"n1"},{"id":"n1"}],"edges":[]})
      assert %{drift_reason: :repeated_card_id, at_risk: false} = canvas(state(same), same)
      assert canvas(state(twins), twins).at_risk
    end

    test "the same cards with other fields, order or top-level keys" do
      both = state(board(["n1", "n2"]))
      other = String.replace(board(["n1", "n2"]), "SECRET n1", "SECRET x")
      assert canvas(both, other).drift_reason == :card_fields
      assert canvas(both, board(["n2", "n1"])).drift_reason == :card_order
      assert canvas(both, board(["n1", "n2"], [{"SECRET", 1}])).drift_reason == :top_level_keys
    end

    test "no card on either side, and a body that is no canvas" do
      keys = ~s({"metadata":1,"nodes":[],"edges":[]})
      other = String.replace(keys, "1", "2")
      assert %{drift_reason: :no_cards, keys_only: true} = canvas(state(keys), other)
      assert canvas(state(keys), "").drift_reason == :no_cards
      assert canvas(state(board(["n1"])), "SECRET {").drift_reason == :body_not_a_canvas
    end
  end

  describe "text" do
    test "line endings, alone or with YAML formatting" do
      assert %{drift_reason: :line_endings, only_in_body: 0, only_in_state: 0} =
               text("a\nb\n", "a\r\nb\r\n")

      assert text("---\nt:\n  - a\n---\nb\n", "---\r\nt: [a]\r\n---\r\nb\r\n").drift_reason ==
               :line_endings
    end

    test "properties" do
      assert text("---\na: 1\n---\nb\n", "---\na: 1\nc: 2\n---\nb\n").drift_reason ==
               :property_only_in_body

      assert text("---\na: 1\nc: 2\n---\nb\n", "---\na: 1\n---\nb\n").drift_reason ==
               :property_only_in_state

      assert text("---\na: 1\n---\nb\n", "---\na: 2\n---\nb\n").drift_reason == :property_value

      assert text("---\na: 1\nc: 2\n---\nb\n", "---\nc: 2\na: 1\n---\nb\n").drift_reason ==
               :property_order

      assert text("b\n", "---\na: 1\n---\nb\n").drift_reason == :property_only_in_body
      assert text("---\na: 1\n---\nb\n", "b\n").drift_reason == :property_only_in_state
      assert text("b\n", "---\n---\nb\n").drift_reason == :empty_frontmatter

      assert text("---\na: 1\n---\nb\n", "---\na: {{x}}: y\n  z\n---\nb\n").drift_reason ==
               :frontmatter_unreadable
    end

    test "a property only the body shows is counted beside any reason" do
      stored = "---\n\"yes\": 1\nSECRET: 2\nc: 3\n---\nb\nmore\n"
      diagnosis = DriftReason.of("---\nc: 3\n---\nb\n", stored, :text, ["yes", "c"])

      assert %{
               drift_reason: :text_only_in_body,
               properties_only_in_body: 2,
               properties_unshown: 1
             } = diagnosis

      refute inspect(diagnosis) =~ "SECRET"
      assert text("a\n", "a\nb\n").properties_only_in_body == 0
    end

    test "properties that cannot be compared are said to be, unless their YAML is equal" do
      odd = "---\na: {{x}}: y\n  z\n---\nb\n"
      assert %{properties_unreadable: true, at_risk: true} = text("---\na: 1\n---\nb\n", odd)
      refute text(odd, odd <> "\n\n").properties_unreadable
      refute text("---\na: 1\n---\nb\n", "---\na: 2\n---\nb\n").properties_unreadable
    end

    test "at risk is what only the stored body holds" do
      assert text("a\n", "a\nb\n").at_risk
      assert text("---\na: 1\n---\nb\n", "---\na: 2\n---\nb\n").at_risk
      refute text("a\nb\n", "a\n").at_risk
      refute text("a\nb\n", "a\r\nb\r\n").at_risk
      # The body lacks a line, and has a property more.
      assert text("a\nb\n", "---\nc: 1\n---\na\n").at_risk

      assert canvas(state(~s({"nodes":[],"edges":[]})), board(["n1"])).at_risk
      assert canvas(state(board(["n1"])), "SECRET {").at_risk
      refute canvas(state(board(["n1"])), "").at_risk

      # More on the state's side hides neither a changed property nor a changed card.
      assert text("---\na: 1\nz: 1\n---\nb\n", "---\na: 2\n---\nb\n").at_risk
      refute text("---\na: 1\nz: 1\n---\nb\n", "---\na: 1\n---\nb\n").at_risk
      card = &~s({"id":"#{&1}","type":"text","text":"#{&2}"})
      two = ~s({"nodes":[#{card.("n1", "x")},#{card.("n2", "x")}],"edges":[]})
      assert canvas(state(two), ~s({"nodes":[#{card.("n1", "y")}],"edges":[]})).at_risk
      refute canvas(state(two), ~s({"nodes":[#{card.("n1", "x")}],"edges":[]})).at_risk
    end

    # A save takes the state's one value, whatever else differs.
    test "a repeated key or a rounded number is at risk beside any other difference" do
      a = ~s({"id":"a","text":"A"})
      twice = ~s({"id":"a","text":"A","text":"b"})
      big = &~s({"id":"a","x":#{&1}})
      board = &~s({"nodes":[#{Enum.join(&1, ",")}],"edges":[]})
      c = ~s({"id":"c"})

      for {state, stored, reason} <- [
            {[a, c], [twice], :cards_only_in_state},
            {[c, a], [twice, c], :card_order},
            {[big.("9007199254740992"), c], [big.("9007199254740993")], :cards_only_in_state}
          ] do
        assert %{drift_reason: ^reason, at_risk: true} = canvas(board.(state), board.(stored))
      end

      refute canvas(board.([a, c]), board.([a])).at_risk
      # The order says which card is on top.
      assert canvas(board.([c, a]), board.([a, c])).at_risk
      assert canvas(board.([a, c]), ~s({"nodes":[#{a}],"nodes":[#{c}],"edges":[]})).at_risk

      state = "---\na: 1\nz: 1\n---\nb\n"

      for yaml <- ["a: 1 # note", "a: 1.10", "a: 1\na: 2"] do
        assert %{at_risk: true} = text(state, "---\n#{yaml}\n---\nb\n"), yaml
      end

      decimal = "---\na: 1.1\nz: 1\n---\nb\n"
      assert text(decimal, "---\na: 1.10\n---\nb\n").at_risk
      assert text(state, "---\na: 1 # note\n---\nb\n").drift_reason == :property_only_in_state
      assert text(state, "---\nz: 1 # note\na: 1\n---\nb\n").at_risk
    end

    test "text the state holds in another order or without a blank line is at risk" do
      assert text("a\nb\n", "b\na\n").at_risk
      assert text("a\nb\n", "a\n\nb\n").at_risk
      assert text("a\nb\nc\n", "  b\n").at_risk
      refute text("a\n\nb\nc\n", "a\nc\n\n\n").at_risk
      # An empty body has nothing to lose.
      refute text("a\n", "").at_risk
      refute text("---\na: 1\n---\nb\n", "---\na: 1\n---\n").at_risk
    end

    test "body text" do
      assert %{drift_reason: :text_only_in_body, only_in_body: 1, only_in_state: 0} =
               text("a\n", "a\nSECRET\n")

      # A line held twice counts twice.
      assert %{drift_reason: :text_only_in_state, only_in_state: 1} = text("a\na\n", "a\n")
      assert text("a\nc\n", "a\nb\n").drift_reason == :text_on_both_sides
      assert text("a\nb\n", "b\na\n").drift_reason == :line_order
      assert text("a\nb\n", "a \n\nb").drift_reason == :whitespace
    end
  end

  describe "changed/2" do
    test "counts only what differs in a changed line, by kind, for each side" do
      assert DriftReason.changed("same\nab 1\n", "same\nab 23\n") ==
               %{state: %{lines: 1, digit: 1}, body: %{lines: 1, digit: 2}}

      assert DriftReason.changed("a b\n", "a\u00A0b\n") ==
               %{state: %{lines: 1, space: 1}, body: %{lines: 1, nbsp: 1}}

      assert DriftReason.changed("---\np:\n  - '.5'\n---\n", "---\np:\n  - .5\n---\n") ==
               %{
                 state: %{lines: 1, quote: 2, digit: 1, other: 1},
                 body: %{lines: 1, digit: 1, other: 1}
               }
    end

    test "names each kind of character" do
      for {char, kind} <- [
            {"x", :letter},
            {"é", :letter},
            {"日", :letter},
            {"\u0301", :mark},
            {"7", :digit},
            {"\u0663", :digit},
            {"\"", :quote},
            {"\u2019", :curly_quote},
            {"\t", :space},
            {"\u2003", :space},
            {"\u00A0", :nbsp},
            {"\uFFFD", :replacement},
            {"\u200B", :invisible},
            {"\uFEFF", :invisible},
            {"\u0007", :control},
            {"\u0085", :control},
            {"!", :other},
            {"\u{1F600}", :other}
          ] do
        assert {char, DriftReason.changed("a\n", "a" <> char <> "\n").body} ==
                 {char, %{:lines => 1, kind => 1}}
      end

      # No diff inside a line that is not valid UTF-8: all of it counts.
      assert DriftReason.changed("a\n", <<"a", 0xFF, "\n">>).body ==
               %{lines: 1, letter: 1, invalid_byte: 1}
    end

    test "changed lines that are tasks or hold a link are counted per side" do
      state = "- [ ] SECRET\n[[SECRET a]]\n[t](u)\n"
      body = "- [x] SECRET\n[[SECRET b]]\nplain\n"

      assert %{state: %{lines: 3, tasks: 1, links: 2}, body: %{lines: 3, tasks: 1, links: 1}} =
               changed = DriftReason.changed(state, body)

      refute inspect(changed) =~ "SECRET"
    end

    test "over 1,000 changed lines a side is compared as a whole, not line by line" do
      changed = fn n ->
        text = fn end_ -> Enum.map_join(1..n, "\n", &"k#{&1} #{end_}") end
        DriftReason.changed(text.("a"), text.("b")).state
      end

      assert changed.(1_000) == %{lines: 1_000, letter: 1_000}
      assert %{lines: 1_001, digit: _} = changed.(1_001)
    end

    test "line endings alone change nothing, a very long change is cut" do
      assert DriftReason.changed("a\nb\n", "a\r\nb\r\n") == %{state: %{}, body: %{}}

      assert %{body: %{letter: 50_000, uncounted_bytes: 10}} =
               DriftReason.changed("", String.duplicate("a", 50_010))
    end
  end

  test "every reason is in the fixed list, and nothing of the note is in the result" do
    pairs = [
      {state(board(["n1"])), board(["n2"], [{"SECRET", 1}]), :canvas},
      {"---\nSECRET: 1\n---\nSECRET\n", "---\nSECRET: 2\n---\nb\n", :text}
    ]

    for {derived, stored, kind} <- pairs do
      diagnosis = DriftReason.of(derived, stored, kind)
      assert diagnosis.drift_reason in DriftReason.reasons(kind)
      refute inspect(diagnosis) =~ "SECRET"
      refute inspect(diagnosis) =~ "n1"

      for {_key, value} <- diagnosis,
          do: assert(is_atom(value) or is_integer(value) or is_boolean(value))
    end
  end
end
