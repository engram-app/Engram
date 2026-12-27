defmodule Engram.Notes.FrontmatterNoKeyLostTest do
  @moduledoc """
  No save may drop a property. The key order used to come from a second
  reading of the block, a `key:` line regex, which skipped every key it could
  not match (`"yes": 1`, `'2024': x`, `a : 1`): the value was stored without a
  place in the order, so the next projection wrote the note without it.
  """
  use Engram.DataCase, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Engram.{Crypto, Notes, Vaults}
  alias Engram.Notes.{CrdtBridge, Frontmatter}

  # Block => its keys. Each is read by both parsers: alone, and beside a value
  # the native rules decline (a float), which sends the block to yamerl.
  @blocks [
    {"\"yes\": 1\ntitle: x\n", ["yes", "title"]},
    {"'2024': x\ntitle: x\n", ["2024", "title"]},
    {"\"a: b\": 1\ntitle: x\n", ["a: b", "title"]},
    {"\"say \\\"hi\\\" \\u00e9\": 1\n", ["say \"hi\" é"]},
    {"'it''s': 1\n", ["it's"]},
    {"'with space': 1\nplain space: 2\n", ["with space", "plain space"]},
    {"'ключ: 日本': 1\n😀: 2\n", ["ключ: 日本", "😀"]},
    {"\"list\":\n  - a\n'after': 1\n", ["list", "after"]},
    {"2024: x\ntitle: x\n", ["2024", "title"]},
    {"true: x\nFalse: y\n", ["true", "False"]},
    {"1.50: x\n-3: y\n", ["1.50", "-3"]},
    {"2024-01-15: x\n'2024-01-16': y\n", ["2024-01-15", "2024-01-16"]},
    {"a : 1\n\"b\" : 2\n", ["a", "b"]},
    {"? k\n: v\nb: 2\n", ["k", "b"]},
    {"{a: 1, 'b': 2, 3: x}\n", ["a", "b", "3"]},
    {"  a: 1\n  b: 2\n", ["a", "b"]},
    {"&x k: 1\n!!str m: 2\n", ["k", "m"]},
    {"<<: {q: 1}\na: 2\n", ["<<", "a"]}
  ]

  defp note(block, body \\ "body\n"), do: "---\n" <> block <> "---\n" <> body

  defp ingested(text) do
    doc = CrdtBridge.new_doc()
    :ok = CrdtBridge.ingest_plaintext(doc, text)
    doc
  end

  defp doc_keys(doc) do
    {order, values} = CrdtBridge.frontmatter_of(doc)
    assert Enum.sort(order) == Enum.sort(Map.keys(values))
    order
  end

  test "every key of a block is stored, shown, and survives the next save" do
    for {block, keys} <- @blocks, eol <- ["\n", "\r\n"] do
      doc = block |> String.replace("\n", eol) |> note() |> ingested()
      assert doc_keys(doc) == keys, inspect(block)

      # The second save reads our own rendering, where such a key is quoted.
      shown = CrdtBridge.project_doc(doc)
      :ok = CrdtBridge.ingest_plaintext(doc, shown <> "more\n")
      assert doc_keys(doc) == keys, inspect(shown)
      assert CrdtBridge.project_doc(doc) == shown <> "more\n"
    end
  end

  # #3392: `zip: 01234` was saved as 1234.
  test "a number keeps its characters through this save and the next" do
    doc = ingested(note("zip: 01234\nphone: 0044123\nver: 1.10\nn: 3\n"))
    shown = CrdtBridge.project_doc(doc)
    assert shown == note("zip: '01234'\nphone: '0044123'\nver: '1.10'\n'n': 3\n")

    :ok = CrdtBridge.ingest_plaintext(doc, String.replace(shown, "'n': 3", "'n': 4"))
    assert CrdtBridge.project_doc(doc) == String.replace(shown, "'n': 3", "'n': 4")
  end

  test "both parsers read the same keys" do
    for {block, keys} <- @blocks do
      assert {:ok, ^keys, values, []} = Frontmatter.parse(block)
      assert {:ok, ^keys, ^values, []} = Frontmatter.parse_yaml(block)
      assert {:ok, ^keys, ^values, _} = Frontmatter.parse_for_ingest_yaml(block)
    end

    # The quoted ones without anything unusual beside them stay native.
    assert [{"yes", "1"}, {"a: b", "2"}] =
             Engram.Native.frontmatter_parse("\"yes\": 1\n'a: b': 2\n")
  end

  test "a repeated key keeps its first value, however each is quoted" do
    for block <- ["a: 1\n\"a\": 2\n", "'a': 1\na: 2.5\n", "a : 1\n'a': 2\n"] do
      assert Frontmatter.parse_for_ingest(block) == {:ok, ["a"], %{"a" => "1"}, %{}}
    end
  end

  test "a quoted key whose value is not JSON keeps its verbatim span" do
    text = note("\"a: b\": {[x, y]: 1}\nt: 1\n")
    doc = ingested(text)
    assert CrdtBridge.project_doc(doc) == text

    assert {:ok, ["t"], _, [%{key: "a: b", line: 1, snippet: "a: b:"}]} =
             Frontmatter.parse("\"a: b\": {[x, y]: 1}\nt: 1\n")
  end

  test "a block with a key that names no property stays text" do
    for block <- [
          "null: x\na: 1\n",
          "[a, b]: 1\na: 1\n",
          "1: a\n\"1\": b\n",
          "a: 1.5\n...\nb: 2\n",
          # A missing space: yamerl joins the lines into one key.
          "date:2024\nb: 1\n",
          "date:2024\n\nb: 1\n",
          "date:2024\r\n\r\nb: 1\r\n",
          "a:\n  date:2024\n  b: 1\n",
          "a:\n  - date:2024\n\n    b: 1\n",
          # yamerl reads this alias as the list's first item.
          "a: &x [p, q]\nb: *x\n",
          "a: &x {p: 1}\nb: *x\n",
          "a: &x[p, q]\nb: *x\n",
          "{\"a\":&x [p, q], b: *x}\n"
        ] do
      doc = ingested(note(block))
      assert CrdtBridge.frontmatter_of(doc) == {[], %{}}
      assert CrdtBridge.project_doc(doc) == note(block)
    end
  end

  test "a key joined from two lines is invalid YAML, its value never reported" do
    assert Frontmatter.parse("date:2024\nb: 1\n") == :error
    assert Frontmatter.parse("date:2024\n\nb: 1\n") == :error
    assert Frontmatter.parse("a:\n  date:2024\n  b: 1\n") == :error
    # The same shapes spelled as YAML allows are read.
    assert {:ok, ["a b", "c d"], _, _} = Frontmatter.parse("a b : 1\n'c d' : 2\n")

    assert {:ok, ["a"], %{"a" => ~s({"b c":1,"d":[{"e f":2}]})}, _} =
             Frontmatter.parse("a:\n  b c: 1\n  d:\n    - e f: 2\n")
  end

  test "an alias of a block collection or a scalar is read, and a lone & or * is text" do
    assert {:ok, ["a", "b"], %{"b" => ~s(["p"])}, _} =
             Frontmatter.parse_for_ingest("a: &x\n  - p\nb: *x\n")

    assert {:ok, ["a", "b"], %{"b" => ~s("p")}, _} =
             Frontmatter.parse_for_ingest("a: &x p\nb: *x\n")

    assert {:ok, ["a", "b"], _, _} =
             Frontmatter.parse_for_ingest("a: 'R&D [x]'\nb: 1.5 * 2\n")
  end

  test "number keys on one long line cost no more than text keys" do
    block = fn prefix -> "{" <> Enum.map_join(1..1500, ", ", &"#{prefix}#{&1}: a") <> "}\n" end

    work = fn block ->
      {:reductions, before} = Process.info(self(), :reductions)
      assert {:ok, keys, _, _} = Frontmatter.parse_for_ingest_yaml(block)
      assert length(keys) == 1500
      {:reductions, later} = Process.info(self(), :reductions)
      later - before
    end

    assert work.(block.("")) < 2 * work.(block.("k"))
  end

  property "the keys in are the keys out, on both parsers" do
    chars = String.graphemes("ab Zé日😀09.-+#'\"\\,[]{}!&*|>@`%~?_=/<:")

    key =
      chars
      |> member_of()
      |> list_of(min_length: 1, max_length: 8)
      |> map(&Enum.join/1)

    check all(
            keys <- uniq_list_of(key, min_length: 1, max_length: 5),
            value <- member_of(["1", "1.5", ~s("x"), ~s(["a"]), ~s({"b":1})])
          ) do
      block = Frontmatter.emit(keys, Map.new(keys, &{&1, value}))
      assert {:ok, ^keys, _, _} = Frontmatter.parse_for_ingest(block)
      assert {:ok, ^keys, _, _} = Frontmatter.parse_for_ingest_yaml(block)
      assert block |> note() |> ingested() |> CrdtBridge.project_doc() == note(block)
    end
  end

  describe "a value stored with no place in the order" do
    setup do
      doc = ingested(note("title: x\ngone: 1\n"))
      Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "lost", "1")
      %{doc: doc}
    end

    test "is kept by a save that lacks it, while a shown key is deleted", %{doc: doc} do
      :ok = CrdtBridge.ingest_plaintext(doc, note("title: y\n"))
      assert CrdtBridge.frontmatter_of(doc) == {["title"], %{"title" => ~s("y"), "lost" => "1"}}

      # Removing the whole block is the same rule.
      :ok = CrdtBridge.ingest_plaintext(doc, "body\n")
      assert CrdtBridge.frontmatter_of(doc) == {[], %{"lost" => "1"}}
      assert CrdtBridge.project_doc(doc) == "body\n"
    end

    test "takes the text's value when the key comes back, and can be deleted", %{doc: doc} do
      :ok = CrdtBridge.ingest_plaintext(doc, note("lost: 2\n"))
      assert CrdtBridge.frontmatter_of(doc) == {["lost"], %{"lost" => "2"}}
      :ok = CrdtBridge.ingest_plaintext(doc, "body\n")
      assert CrdtBridge.frontmatter_of(doc) == {[], %{}}
    end
  end

  describe "lifting a fence out of the body" do
    defp with_body(text) do
      doc = CrdtBridge.new_doc()
      Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, text)
      doc
    end

    test "keeps quoted and numeric keys" do
      doc = with_body(note("\"yes\": 1\n2024: x\n"))
      :ok = CrdtBridge.normalize_doc(doc)
      assert doc_keys(doc) == ["yes", "2024"]
      assert CrdtBridge.body_of(doc) == "body\n"
    end

    test "shows the fence's value where the stored one had no place" do
      doc = with_body(note("\"yes\": 1\n"))
      Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "yes", "9")
      :ok = CrdtBridge.normalize_doc(doc)
      assert CrdtBridge.project_doc(doc) == note("'yes': 1\n")
    end

    test "leaves the text alone when any key cannot be stored" do
      text = note("[a, b]: 1\nx: 1\n")
      doc = with_body(text)
      :ok = CrdtBridge.normalize_doc(doc)
      assert CrdtBridge.project_doc(doc) == text
      assert CrdtBridge.frontmatter_of(doc) == {[], %{}}
    end
  end

  test "a parse whose keys and order differ is refused and logged without the key" do
    good = {:ok, ["a", "b"], %{"a" => "1"}, %{"b" => "b: x"}}
    assert CrdtBridge.whole_or_error(good, []) == good

    for bad <- [
          {:ok, ["a"], %{"a" => "1", "secretkey" => "2"}, %{}},
          {:ok, ["a", "secretkey"], %{"a" => "1"}, %{}}
        ] do
      log =
        capture_log(fn ->
          assert CrdtBridge.whole_or_error(bad, log_id: "note-1") == :error
        end)

      assert log =~ "block kept as text"
      refute log =~ "secretkey"
      refute log =~ "note-1"
    end
  end

  describe "through the write path" do
    setup do
      user = insert(:user)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
      {:ok, user} = Crypto.ensure_user_dek(user)
      {:ok, vault, _} = Vaults.register_vault(user, "Keys", Ecto.UUID.generate())

      save = fn content ->
        {:ok, _} =
          Notes.upsert_note(user, vault, %{"path" => "k.md", "content" => content}, actor: "api")

        {:ok, note} = Notes.get_note(user, vault, "k.md")
        {:ok, stored} = Notes.authoritative_content(user, note)
        stored
      end

      %{save: save}
    end

    test "three saves keep the property", %{save: save} do
      first = save.(note("yes: 1\n2024: x\ntitle: t\n"))
      assert first == note("'yes': 1\n'2024': x\ntitle: t\n")
      second = save.(first <> "one\n")
      assert second == first <> "one\n"
      assert save.(second <> "two\n") == second <> "two\n"
    end

    # Such a key used to reach `KeyAliases.canonical/1`, which takes text only:
    # the save raised and nothing was stored.
    for {key, shown} <- [{"2024", "'2024'"}, {"true", "'true'"}, {"1.5", "'1.5'"}] do
      test "a bare `#{key}:` is saved as a property", %{save: save} do
        assert save.(note("#{unquote(key)}: x\n")) == note("#{unquote(shown)}: x\n")
      end
    end

    # No property can have such a name: the note is saved as it was written.
    for key <- ["null", "[a, b]", "{a: b}"] do
      test "a `#{key}:` key is saved as text", %{save: save} do
        text = note("#{unquote(key)}: x\ntitle: t\n")
        assert save.(text) == text
      end
    end
  end
end
