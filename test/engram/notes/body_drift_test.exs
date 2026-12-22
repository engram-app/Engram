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
    @derived "---\na: 1\ntags:\n  - x\n  - \"y z\"\n---\nbody\n"

    defp fm_class(block), do: class(@derived, "---\n" <> block <> "---\nbody\n")

    for {name, block} <- [
          {"a comment line first", "# keep\na: 1\ntags: [x, y z]\n"},
          {"a comment line between keys", "a: 1\n# keep\ntags: [x, y z]\n"},
          {"a comment line in a list", "a: 1\ntags:\n  - x\n  # keep\n  - y z\n"},
          {"a comment line last", "a: 1\ntags: [x, y z]\n# keep\n"},
          {"a comment after a value", "a: 1 # keep\ntags: [x, y z]\n"},
          {"another value of a repeated key", "a: 1\ntags: [x, y z]\na: 2\n"},
          {"a repeated key's other list", "a: 1\ntags: [x, y z]\ntags: [x]\n"},
          {"a repeated key's value of another type", "a: 1\ntags: [x, y z]\na: \"1\"\n"},
          {"a repeated key's value split elsewhere", "a: 1\ntags: [x, y z]\ntags: [xy, z]\n"}
        ] do
      test name do
        assert fm_class(unquote(block)) == :frontmatter_text_lost
      end
    end

    for {name, block} <- [
          {"a flow list", "a: 1\ntags: [x, y z]\n"},
          {"other quotes", "a: 1\ntags: ['x', \"y z\"]\n"},
          {"list items at column 0", "a: 1\ntags:\n- x\n- y z\n"},
          {"spacing and blank lines", "a:   1\n\ntags:   [ x,  y z ]\n\n"},
          {"every key twice, same values", "a: 1\ntags: [x, y z]\na: 1\ntags: [x, y z]\n"}
        ] do
      test "#{name} is format only" do
        assert fm_class(unquote(block)) == :frontmatter_format_only
      end
    end

    test "a # inside a value is not a comment" do
      derived = "---\na: \"x #y\"\n---\nbody\n"
      assert class(derived, "---\na: 'x #y'\n---\nbody\n") == :frontmatter_format_only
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

    test "a blank doc against a real board is the known keep-the-body shape" do
      {:ok, state} = Yex.encode_state_as_update(CrdtBridge.new_doc())
      derived = derived(state, "Board.canvas")
      board = ~s({"nodes":[{"id":"a","type":"text","text":"x","x":0,"y":0}],"edges":[]})

      assert class(derived, board, :canvas) == :canvas_blank_with_body

      assert class(derived, ~s({"nodes":[],"edges":[],"extra":1}), :canvas) ==
               :canvas_blank_with_body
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
               :canvas_blank,
               :frontmatter_text_lost,
               :canvas_blank_with_body
             ]

    assert BodyDrift.only_stored() == [:frontmatter_text_lost, :canvas_blank_with_body]
    assert :unexplained in BodyDrift.classes()
  end
end
