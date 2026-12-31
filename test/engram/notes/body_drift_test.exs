defmodule Engram.Notes.BodyDriftTest do
  @moduledoc """
  Golden tests for the drift classifier (`BodyDrift.classify/3`), one per
  root-caused staging shape (B0 audit, 12-16: 696 markdown + 2 canvas
  mismatches, 0 unexplained):

    * bucket A (685): `content_ct` holds every frontmatter key twice (the
      emit before the #2579 order dedupe); the doc's order array holds the
      duplicates and the derive emits each key once.
    * bucket B (11): `content_ct` is the uploaded `tags: [a, b]`; the CRDT
      emits a block list.
    * bucket C (2): blank canvas variants.

  Each derived text comes from a real state through `CrdtText.derive/4`
  and is checked against today's Yex projection, so the cases are the
  shapes the audit and the shadow see. Removing a class makes its case
  `:unexplained` and the test red. No note text is printed on failure.
  """
  use ExUnit.Case, async: true

  alias Engram.Notes.{BodyDrift, CanvasCodec, CrdtBridge, CrdtText, Frontmatter}

  @md "Golden.md"

  defp seed(text) do
    {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, text, CrdtBridge.merge_opts(@md))
    state
  end

  # The derive, pinned to today's projection of the same state.
  defp derived(state, path \\ @md) do
    kind = CrdtText.kind(path)
    assert {:ok, text, _clients} = CrdtText.derive(state, [], kind)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    assert text == CrdtBridge.project(doc, path), "derive differs from the Yex projection"
    text
  end

  defp class(derived, stored, kind \\ :text) do
    refute derived == stored, "fixture is not a mismatch"
    BodyDrift.classify(derived, stored, kind)
  end

  describe "bucket A: duplicated frontmatter keys" do
    test "a doc whose order array holds every key twice" do
      state = seed("---\ntags:\n  - a\n  - b\nreviewed: true\n---\nthe body\n")
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      order = Yex.Doc.get_array(doc, "frontmatter_order")
      Yex.Array.push(order, "tags")
      Yex.Array.push(order, "reviewed")
      {:ok, state} = Yex.encode_state_as_update(doc)

      derived = derived(state)
      {block, body} = Frontmatter.split(derived)
      {:ok, keys, values, []} = Frontmatter.parse(block)
      assert keys == ["tags", "reviewed"], "the derive emits each key once"

      # What the emit wrote before #2579: every order entry, duplicates too.
      stored =
        "---\n" <> Enum.map_join(keys ++ keys, &Frontmatter.emit([&1], values)) <> "---\n" <> body

      assert class(derived, stored) == :frontmatter_format_only
    end
  end

  describe "bucket B: tags flow list vs block list" do
    test "the uploaded flow list against the CRDT's block list" do
      uploaded = "---\ntitle: Hi\ntags: [a, b]\n---\nthe body\n"
      derived = derived(seed(uploaded))

      assert class(derived, uploaded) == :frontmatter_format_only
    end
  end

  # Parsing drops these, so equal parsed values do not mean equal text.
  describe "frontmatter text only the stored body holds" do
    # The derived side is the emit of what the stored block parses to.
    # The state of a note saved before #3392: numbers as values.
    defp fm_class(block) do
      {:ok, order, values, []} = Frontmatter.parse_by_value(block)
      derived = "---\n" <> Frontmatter.emit(Enum.uniq(order), values) <> "---\nbody\n"
      class(derived, "---\n" <> block <> "---\nbody\n")
    end

    for {name, block} <- [
          {"line first", "# c\na: 1\n"},
          {"line between keys", "a: 1\n# c\nb: 2\n"},
          {"line last", "a: 1\n# c\n"},
          {"after a value", "a: 1 # c\n"},
          {"in a block list", "a:\n  - x\n  # c\n  - y\n"},
          {"in a flow list", "a: [x, # c\n  y]\n"},
          {"in a nested map", "a:\n  b: 1 # c\n"},
          {"after a multi-line value", "a: |\n  x\n# c\n"},
          {"with no text", "a: 1 #\n"},
          {"beside a value with a #", "a: 'x#y' # c\n"},
          {"beside an escape spelled in the value", ~S(a: "\\\x7823" # c) <> "\n"},
          {"beside an escaped #", ~S(a: "x\x23y" # c) <> "\n"},
          {"beside a repeated value with a #", "a: 'x#y'\na: 'x#y' # c\n"}
        ] do
      test "a comment #{name}" do
        assert fm_class(unquote(block)) == :frontmatter_lost_comment
      end
    end

    for {name, block} <- [
          {"another value", "a: 1\na: 2\n"},
          {"another list", "a: [x, y]\na: [x]\n"},
          {"another type", "a: 1\na: '1'\n"},
          {"the same letters split elsewhere", "a: [x, y z]\na: [x y, z]\n"},
          {"null first", "a:\na: 1\n"},
          {"null second", "a: 1\na:\n"},
          {"in a nested map", "a:\n  b: 1\n  b: 2\n"},
          {"in a flow map with a bare key", "a: {b, c: 1, c: 2}\n"},
          {"in a list item", "a:\n  - b: 1\n    b: 2\n"},
          {"in a repeated key's own value", "a: {b: 1}\na: {b: 1, b: 2}\n"}
        ] do
      test "a repeated key: #{name}" do
        assert fm_class(unquote(block)) == :frontmatter_lost_repeated_key
      end
    end

    for {name, block} <- [
          {"an alias", "a: &x 1\nb: *x\n"},
          {"an unused anchor", "a: &keep x\n"},
          {"an anchor on a value like one", "a: &keep '&x'\n"},
          {"a tag", "a: !!str x\n"}
        ] do
      test "#{name} is not proven equal" do
        assert fm_class(unquote(block)) == :frontmatter_lost_other_text
      end
    end

    # For a version, a postcode or an id the characters are the value.
    for {name, block} <- [
          {"a trailing zero", "v: 1.10\n"},
          {"a leading zero", "zip: 01234\n"},
          {"a plus sign", "a: +5\n"},
          {"more digits than a float holds", "a: 3.14159265358979323846\n"},
          {"hex", "a: 0x1F\n"},
          {"octal", "a: 0o17\n"},
          {"1e3", "a: 1e3\n"},
          {"no digit before the point", "a: .5\n"},
          {"a whole float we write with an exponent", "a: 1000.0\n"},
          {"the same in a list", "a: [1500.0, 2]\n"},
          {"the same in a nested map, negative", "a:\n  b: -25000.0\n"},
          {"in a flow list", "a: [1.10, 2]\n"},
          {"in a block list", "a:\n  - 2\n  - 007\n"},
          {"in a nested map", "a:\n  b: 1.10\n"},
          {"beside a number we spell as is", "a: 1.1\nb: 1.10\n"},
          {"in a repeat of the same value", "a: 1.1\na: 1.10\n"}
        ] do
      test "a number's own spelling: #{name}" do
        assert fm_class(unquote(block)) == :frontmatter_lost_number_text
      end
    end

    # Text to the parser, so the emit keeps every character: nothing to lose.
    for value <- ~w(1_000 2024-01-05 2024-1-5 12:30 1:30 12:30:45 2024-01-05T10:00:00Z
                    2024-01-05T10:00:00.50+02:00) ++ ["2024-01-05 10:00:00"] do
      test "#{value} is emitted as written, and another quoting is format only" do
        {:ok, order, values, []} = Frontmatter.parse("a: #{unquote(value)}\n")
        assert Frontmatter.emit(order, values) == "a: #{unquote(value)}\n"
        assert fm_class(~s(a: "#{unquote(value)}"\n)) == :frontmatter_format_only
      end
    end

    for {name, block} <- [
          {"null", "a: null\n"},
          {"~", "a: ~\n"},
          {"True", "a: True\n"},
          {"FALSE", "a: FALSE\n"},
          {"a number list in flow style", "a: [1, 2.5]\n"},
          {"an escaped quote", ~S(a: "x \"y\" z") <> "\n"},
          {"folded text", "a: >\n  x\n  y\n"},
          {"a flow map as the whole block", "{a: 1, b: 2}\n"},
          {"nested keys not in sorted order", "a:\n  z: 1\n  b: 2\n"},
          {"a flow list", "a: [x, y z]\n"},
          {"list items at column 0", "a:\n- x\n- y z\n"},
          {"single quotes", "a: 'x'\n"},
          {"double quotes", ~s(a: "x"\n)},
          {"a quoted key", ~s("a": 1\n)},
          {"wide spacing", "a:   1\n"},
          {"blank lines", "a: 1\n\nb: 2\n\n"},
          {"CRLF", "a: 1\r\nb: 2\r\n"},
          {"a nested flow map", "a: {b: 1, c: 2}\n"},
          {"every key twice, same values", "a: 1\nb: [x]\na: 1\nb: [x]\n"},
          {"a # in a quoted value", ~s(a: "x #y"\n)}
        ] do
      test "format only: #{name}" do
        assert fm_class(unquote(block)) == :frontmatter_format_only
      end
    end
  end

  describe "bucket C: blank canvas" do
    test "every way of writing an empty board" do
      {:ok, state} = Yex.encode_state_as_update(CrdtBridge.new_doc())
      derived = derived(state, "Board.canvas")
      assert derived == BodyDrift.blank_canvas()

      for stored <- [
            "{}",
            ~s({"nodes":[],"edges":[]}),
            ~s({\n  "nodes": [],\n  "edges": []\n}\n),
            ~s({"edges":[]}),
            ""
          ] do
        assert class(derived, stored, :canvas) == :canvas_blank
      end
    end

    test "a second nodes key with cards is no empty board" do
      twice = ~s({"nodes":[],"nodes":[{"id":"z"}],"edges":[]})
      assert class(BodyDrift.blank_canvas(), twice, :canvas) == :canvas_blank_with_body
      assert BodyDrift.board_lost?(BodyDrift.blank_canvas(), twice)
    end

    test "a blank doc against a real board is the known keep-the-body shape" do
      {:ok, state} = Yex.encode_state_as_update(CrdtBridge.new_doc())
      derived = derived(state, "Board.canvas")
      board = ~s({"nodes":[{"id":"a","type":"text","text":"x","x":0,"y":0}],"edges":[]})

      assert class(derived, board, :canvas) == :canvas_blank_with_body

      assert class(derived, ~s({"nodes":[],"edges":[],"extra":1}), :canvas) ==
               :canvas_blank_with_body
    end

    test "the same data in other JSON is formatting; any difference is not" do
      derived =
        canvas_text(~s({"k":1,"nodes":[{"id":"a","x":200,"u":[1]},{"id":"b"}],"edges":[]}))

      class = &class(derived, &1, :canvas)

      assert class.(
               ~s({\n\t"edges": [],\n\t"nodes": [{"u":[1.0],"x":2e2,"id":"a"},{"id":"b"}],"k":1}\n)
             ) ==
               :canvas_format_only

      # No `edges` is no edges.
      assert class.(~s({"k":1,"nodes":[{"id":"a","x":200,"u":[1]},{"id":"b"}]})) ==
               :canvas_format_only

      for other <- [
            ~s({"k":2,"nodes":[{"id":"a","x":200,"u":[1]},{"id":"b"}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"a","x":201,"u":[1]},{"id":"b"}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"a","x":"200","u":[1]},{"id":"b"}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"a","x":200,"u":[1,2]},{"id":"b"}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"a","x":200},{"id":"b"}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"b"},{"id":"a","x":200,"u":[1]}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"a","x":200,"u":[1]},{"id":"b"},{"id":"b"}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"a","x":1,"x":200,"u":[1]},{"id":"b"}],"edges":[]}),
            ~s({"k":1,"nodes":[{"id":"a","x":200,"u":[1]},{"id":"b"}],"edges":[{"id":"e"}]}),
            "[]",
            "{"
          ],
          do: assert({other, class.(other)} == {other, :unexplained})

      # The state holds a rounded number: the text alone has the digits.
      long = ~s({"nodes":[{"id":"a","x":9007199254740993}],"edges":[]})
      assert class(canvas_text(long), long, :canvas) == :unexplained
    end

    # Engram#3395: the state has it all, the stored body has nothing to lose.
    test "an empty stored body beside a board or top-level keys was never stored" do
      for json <- [
            ~s({"nodes":[{"id":"a"}],"edges":[]}),
            ~s({"metadata":{"version":"1.0-1.0","frontmatter":{}},"nodes":[],"edges":[]})
          ] do
        assert class(canvas_text(json), "", :canvas) == :canvas_never_stored
        refute BodyDrift.board_lost?(canvas_text(json), "")
        # Only a save can have stored a space.
        assert class(canvas_text(json), " \n", :canvas) == :unexplained
      end

      refute :canvas_never_stored in BodyDrift.only_stored()

      # An empty board that was stored is a copy that differs.
      board = canvas_text(~s({"nodes":[{"id":"a"}],"edges":[]}))
      assert class(board, BodyDrift.blank_canvas(), :canvas) == :unexplained
      # Only a canvas: an old checkpoint never left a markdown body empty.
      assert class("text\n", "", :text) == :unexplained
    end

    defp canvas_text(json) do
      doc = CrdtBridge.new_doc()
      :ok = CanvasCodec.seed_into(doc, json)
      CanvasCodec.project(doc)
    end

    test "a real board that differs is unexplained" do
      doc = CrdtBridge.new_doc()

      :ok =
        CanvasCodec.seed_into(
          doc,
          ~s({"nodes":[{"id":"a","type":"text","text":"x","x":0,"y":0,"width":1,"height":1}],"edges":[]})
        )

      {:ok, state} = Yex.encode_state_as_update(doc)
      derived = derived(state, "Board.canvas")

      assert class(derived, ~s({"nodes":[],"edges":[]}), :canvas) == :unexplained
    end
  end

  describe "anything else stays unexplained" do
    setup do
      %{derived: derived(seed("---\ntitle: Hi\ntags:\n  - a\n  - b\n---\nthe body\n"))}
    end

    test "equal texts match", %{derived: derived} do
      assert BodyDrift.classify(derived, derived, :text) == :match
    end

    test "a different body", %{derived: derived} do
      assert class(derived, String.replace(derived, "the body", "the bodY")) == :unexplained
    end

    test "a different frontmatter value", %{derived: derived} do
      assert class(derived, "---\ntitle: Ho\ntags: [a, b]\n---\nthe body\n") == :unexplained
    end

    test "a missing or an extra key", %{derived: derived} do
      assert class(derived, "---\ntitle: Hi\n---\nthe body\n") == :unexplained
      assert class(derived, "---\ntitle: Hi\ntags: [a, b]\nx: 1\n---\nthe body\n") == :unexplained
    end

    test "the same keys in another order", %{derived: derived} do
      assert class(derived, "---\ntags: [a, b]\ntitle: Hi\n---\nthe body\n") == :unexplained
    end

    test "frontmatter on one side only", %{derived: derived} do
      {_block, body} = Frontmatter.split(derived)
      assert class(derived, body) == :unexplained
    end

    test "a degraded key is raw YAML, never format", %{derived: derived} do
      assert class(derived, "---\ntitle: Hi\ntags: [a, b]\nbad: [unclosed\n---\nthe body\n") ==
               :unexplained
    end
  end

  # One rule for the read and the checkpoint guard.
  test "board_lost?/2: only a board, and only against a projection without one" do
    project = fn json ->
      {:ok, doc} = Engram.Notes.CrdtBridge.doc_from_state(nil)
      :ok = Engram.Notes.CanvasCodec.seed_into(doc, json)
      Engram.Notes.CanvasCodec.project(doc)
    end

    board = ~s({"nodes":[{"id":"a"}],"edges":[]})
    keys = ~s({"metadata":{"nodes":[],"edges":[]},"nodes":[],"edges":[]})

    for none <- ["{}", keys] do
      assert BodyDrift.board_lost?(project.(none), board)
      assert BodyDrift.board_lost?(project.(none), "not a canvas")
      for empty <- ["", " ", "{}"], do: refute(BodyDrift.board_lost?(project.(none), empty))
    end

    # Keys only the stored body holds are kept too; two keys-only texts are not
    # a board against each other.
    assert BodyDrift.board_lost?(project.("{}"), keys)
    refute BodyDrift.board_lost?(project.(keys), ~s({"metadata":{"v":2},"nodes":[],"edges":[]}))

    refute BodyDrift.board_lost?(project.(board), board)
    refute BodyDrift.board_lost?(project.(~s({"nodes":[],"edges":[{"id":"e"}]})), board)
  end

  # One rule for "is there anything to compare", shared by the audit and the
  # shadow so their no-compare classes cannot drift apart.
  test "uncompared/4: the no-compare outcomes, nil when a derive is due" do
    assert BodyDrift.uncompared(nil, "state", false, "body") == :other
    assert BodyDrift.uncompared(nil, nil, true, "") == :other
    assert BodyDrift.uncompared(:text, nil, true, "") == :tail_only
    assert BodyDrift.uncompared(:text, nil, true, "body") == :null_state_with_content
    assert BodyDrift.uncompared(:canvas, nil, true, "{}") == :null_state_with_content
    assert BodyDrift.uncompared(:text, nil, false, "") == :empty
    assert BodyDrift.uncompared(:canvas, nil, false, "{}") == :null_state_with_content
    assert BodyDrift.uncompared(:text, "state", false, "body") == nil
    assert BodyDrift.uncompared(:canvas, "state", true, "") == nil
  end

  test "the explained classes are exactly the root-caused ones" do
    assert BodyDrift.explained() ==
             [
               :frontmatter_format_only,
               :frontmatter_quotes_only,
               :canvas_blank,
               :canvas_format_only,
               :canvas_never_stored,
               :frontmatter_lost_comment,
               :frontmatter_lost_repeated_key,
               :frontmatter_lost_number_text,
               :frontmatter_lost_other_text,
               :canvas_blank_with_body
             ]

    assert BodyDrift.only_stored() ==
             BodyDrift.explained() --
               [
                 :frontmatter_format_only,
                 :frontmatter_quotes_only,
                 :canvas_blank,
                 :canvas_format_only,
                 :canvas_never_stored
               ]

    assert :unexplained in BodyDrift.classes()
  end

  describe "text stored without its quotes" do
    # {the state's block, the stored block}
    defp quotes(ours, stored),
      do: BodyDrift.classify("---\n#{ours}---\nb\n", "---\n#{stored}---\nb\n", :text)

    test "is its own class" do
      assert quotes("p: '.5'\n", "p: .5\n") == :frontmatter_quotes_only
      assert quotes("a: 1\np: 'x\t#y'\n", "a: 1\np: x\t#y\n") == :frontmatter_quotes_only
    end

    # What Engram#3395 left: a list item or map entry, not only a top-level value.
    test "is its own class inside a list or map too" do
      for {ours, stored} <- [
            {"p:\n  - '.5'\n", "p:\n  - .5\n"},
            {"p:\n  - a\n  - '.5'\n  - '+'\nq: 1\n", "p:\n  - a\n  - .5\n  - +\nq: 1\n"},
            {"p:\n  a: '.5'\n  b: x\n", "p:\n  a: .5\n  b: x\n"},
            {"p:\n  - a: '.5'\n    b: 1\n", "p:\n  - a: .5\n    b: 1\n"},
            {"a: '.5'\np:\n  - '.5'\n", "a: .5\np:\n  - .5\n"}
          ] do
        assert {stored, quotes(ours, stored)} == {stored, :frontmatter_quotes_only}
      end
    end

    # The state's side as our own emitter writes it, not as a test spells it.
    test "matches what the emitter writes for text in a list and a map" do
      for {value, stored} <- [
            {~s([".5","a"]), "p:\n  - .5\n  - a\n"},
            {~s({"a":".5","b":"x"}), "p:\n  a: .5\n  b: x\n"}
          ] do
        ours = Engram.Notes.Frontmatter.emit(["p"], %{"p" => value})
        assert byte_size(ours) == byte_size(stored) + 2
        assert {value, quotes(ours, stored)} == {value, :frontmatter_quotes_only}
      end
    end

    # A bare `.5` reads as the text the state holds, so what is left to lose
    # is named. Never format only: a reader without that rule sees a number.
    test "beside a comment or in another list style is never format only" do
      assert quotes("p: '.5'\n", "p: .5 # half\n") == :frontmatter_lost_comment
      assert quotes("p: '.5'\n", "# half\np: .5\n") == :frontmatter_lost_comment
      assert quotes("p:\n  - '.5'\n", "p: [.5]\n") == :frontmatter_lost_number_text
      assert quotes("p:\n  - '.5'\n", "p:\n    - .5\n") == :frontmatter_lost_number_text
    end

    # Text against another type is a real difference: a number we write as it
    # is typed, true, null, a list. No release wrote such text bare.
    test "text against a number, boolean, null or list stays unexplained" do
      for text <- ["5", "-1.5", "true", "null", "~", "[a]", "{a: 1}"],
          {ours, stored} <- [
            {"p: '#{text}'\n", "p: #{text}\n"},
            {"p:\n  - '#{text}'\n", "p:\n  - #{text}\n"},
            {"p:\n  a: '#{text}'\n", "p:\n  a: #{text}\n"},
            {"p:\n  - '.5'\n  - '#{text}'\n", "p:\n  - .5\n  - #{text}\n"}
          ] do
        assert {stored, quotes(ours, stored)} == {stored, :unexplained}
      end
    end

    test "text against a nested map or list, or cut text, stays unexplained" do
      for text <- ["a: b", "a:", "- x", "? x", "x # y", "\"x\"", "&a b"],
          {ours, stored} <- [
            {"p: '#{text}'\n", "p: #{text}\n"},
            {"p:\n  - '#{text}'\n", "p:\n  - #{text}\n"},
            {"p:\n  a: '#{text}'\n", "p:\n  a: #{text}\n"}
          ] do
        assert {stored, quotes(ours, stored)} == {stored, :unexplained}
      end
    end

    # A state from before #3392 holds the value, its characters are lost.
    test "a number held by value is not lost quotes, a typed one held as text is" do
      for {ours, stored, class} <- [
            {"p:\n  - 1.1\n", "p:\n  - 1.10\n", :frontmatter_lost_number_text},
            {"p:\n  a: 1234\n", "p:\n  a: 01234\n", :frontmatter_lost_number_text},
            {"p:\n  - '1.1'\n", "p:\n  - 1.10\n", :unexplained},
            {"p:\n  - '.5'\n  - 1.1\n", "p:\n  - .5\n  - 1.10\n", :unexplained},
            {"p:\n  - '1.10'\n", "p:\n  - 1.10\n", :frontmatter_quotes_only},
            {"p:\n  a: '01234'\n", "p:\n  a: 01234\n", :frontmatter_quotes_only}
          ] do
        assert {stored, quotes(ours, stored)} == {stored, class}
      end
    end

    test "any other difference stays unexplained" do
      for {ours, stored} <- [
            # another number, the characters differ
            {"p: '.5'\n", "p: 0.5\n"},
            {"p: '.5'\n", "p: .6\n"},
            # the state holds the number, the body the text
            {"p: 0.5\n", "p: '.5'\n"},
            # one more key, another order
            {"p: '.5'\n", "p: .5\nq: 1\n"},
            {"p: '.5'\nq: 1\n", "q: 1\np: .5\n"},
            {"p: '.5'\nq: a\n", "p: .5\nq: b\n"},
            # in a list or map: another value, order or key
            {"p:\n  - '.5'\n", "p:\n  - .6\n"},
            {"p:\n  - '.5'\n  - a\n", "p:\n  - .5\n  - b\n"},
            {"p:\n  - '.5'\n  - a\n", "p:\n  - a\n  - .5\n"},
            {"p:\n  a: '.5'\n", "p:\n  b: .5\n"},
            # quotes that are part of a text: plain, or inside block text
            {"p:\n  - a - 'x'\n", "p:\n  - a - x\n"},
            {"p: |\n  - 'x'\n  - b\n", "p: |\n  - x\n  - b\n"},
            {"p:\n  - |\n    - 'x'\n    - b\n", "p:\n  - |\n    - x\n    - b\n"}
          ] do
        assert {stored, quotes(ours, stored)} == {stored, :unexplained}
      end

      assert BodyDrift.classify("---\np: '.5'\n---\nb\n", "---\np: .5\n---\nc\n", :text) ==
               :unexplained
    end
  end
end
