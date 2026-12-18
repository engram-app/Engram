defmodule Engram.KeywordStore.TantivyScriptStemsTest do
  @moduledoc """
  kwsearch index vnext (gen 2) stems Cyrillic, Greek and Arabic notes.

  A note with no Latin-script language (`LangDetect.detect/1` is nil for
  any text without a Latin letter) is indexed raw in gen 1, yet a query
  always has a language (`LangDetect.for_query/1` falls back to `:en`), and
  the tokenizer stems a Cyrillic, Greek or Arabic token by its script
  whenever some language is set. So a query's stems never met a doc's. Gen 2
  feeds such a note with the script-only rule (`LangDetect.for_gen/2`);
  gen 1 and the sparse store keep today's tokens.
  """
  use ExUnit.Case, async: true

  alias Engram.KeywordIndex.LangDetect
  alias Engram.KeywordIndex.QdrantSparse
  alias Engram.KeywordIndex.Tokenizer
  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy
  alias Engram.Native
  alias Engram.Test.GoldenFixture

  @key :binary.copy(<<7>>, 32)

  defp key(language, gens), do: %FeedKey{filter_key: @key, language: language, gens: gens}

  defp dims(column), do: for(<<d::little-32, _n::little-32 <- column>>, into: MapSet.new(), do: d)

  # The note's own language decision (what `Indexing.note_language/1` asks).
  defp doc_terms(text, gens) do
    [{"p", column}] =
      Tantivy.feed_terms([%{id: "p", text: text}], key(LangDetect.detect(text), gens))

    column
  end

  # The search path's own query encode (`Engram.Search.sparse_query/2`).
  defp query_dims(query),
    do: MapSet.new(QdrantSparse.encode_query(query, @key, LangDetect.for_query(query)).indices)

  for {script, doc, query} <- [
        {"Russian", "Московские библиотеки открылись после ремонта", "библиотека"},
        {"Arabic", "المكتبات العامة مفتوحة اليوم", "مكتبة"},
        {"Greek", "Οι βιβλιοθήκες άνοιξαν σήμερα", "βιβλιοθήκη"}
      ] do
    test "a #{script} doc and a #{script} query share the stemmed term in gen 2, not gen 1" do
      doc = unquote(doc)
      query = unquote(query)
      assert LangDetect.detect(doc) == nil, "no Latin-script language: indexed raw in gen 1"

      # Different inflections: no raw token in common, only the stem.
      assert MapSet.disjoint?(dims(doc_terms(doc, [1])), query_dims(query)),
             "gen 1 must stay as it was"

      refute MapSet.disjoint?(dims(doc_terms(doc, [2])), query_dims(query))
    end
  end

  test "while both are written, gen 1 gets today's column byte for byte and gen 2 the stemmed one" do
    doc = "Московские библиотеки открылись"

    [{"p", %{1 => gen1, 2 => gen2}}] =
      Tantivy.feed_terms([%{id: "p", text: doc}], key(nil, [1, 2]))

    assert [gen1] == Native.keyword_feed_terms([doc], @key, nil)
    assert [gen2] == Native.keyword_feed_terms([doc], @key, :script)
    assert MapSet.subset?(dims(gen1), dims(gen2))
  end

  test "a note with a language gets one column for every generation (no second tokenize)" do
    doc = "the deployment process was tested today, библиотеки"
    assert [{"p", column}] = Tantivy.feed_terms([%{id: "p", text: doc}], key(:en, [1, 2]))
    assert is_binary(column)
  end

  test "terms counted by the sparse encode are reused only where the language is theirs" do
    counted = Native.keyword_feed_terms(["ferritin"], @key, :en) |> hd()
    assert [{"p", ^counted}] = Tantivy.feed_terms([%{id: "p", terms: counted}], key(:en, [1, 2]))
    # A seed section's empty terms stay empty in every generation.
    assert [{"s", %{1 => "", 2 => ""}}] =
             Tantivy.feed_terms([%{id: "s", terms: ""}], key(nil, [1, 2]))

    refute FeedKey.one_language?(key(nil, [1, 2]))
    assert FeedKey.one_language?(key(nil, [1]))
    assert FeedKey.one_language?(key(:de, [1, 2]))
  end

  describe "LangDetect.for_gen/2" do
    test "gen 1 keeps the detected language; gen 2 stems by script when there is none" do
      assert LangDetect.for_gen(nil, 1) == nil
      assert LangDetect.for_gen(:de, 1) == :de
      assert LangDetect.for_gen(nil, 2) == :script
      assert LangDetect.for_gen(:de, 2) == :de
      # tokenizer.rs SCRIPT_ONLY: a code with no Snowball algorithm.
      refute "script" in Native.stem_languages()
    end

    test "the script-only rule stems no Latin token and leaves CJK as bigrams" do
      for text <- ["café grazie running shoes", "foo_bar(baz) -> qux", "東京都庁"],
          do: assert(Tokenizer.tokens(text, :script) == Tokenizer.tokens(text, nil), text)
    end

    # 907 real texts (lang_detect_golden.json). Gen 2 changes no text's
    # language where it had one, and no raw text's tokens unless it holds a
    # Cyrillic, Greek or Arabic letter.
    test "golden set: only raw texts with a Cyrillic, Greek or Arabic letter change tokens" do
      golden = GoldenFixture.read!("test/support/fixtures/lang_detect_golden.json")
      script = ~r/[\x{0370}-\x{03FF}\x{0400}-\x{04FF}\x{0600}-\x{06FF}\x{0750}-\x{077F}]/u

      changed =
        for %{"text" => text} <- golden,
            lang <- [LangDetect.detect(text)],
            Tokenizer.tokens(text, LangDetect.for_gen(lang, 2)) != Tokenizer.tokens(text, lang),
            do: {text, lang}

      assert Enum.all?(changed, fn {text, lang} -> lang == nil and text =~ script end)
      assert length(golden) == 907
      assert Enum.count(golden, &LangDetect.detect(&1["text"])) == 648
      # Before: 648 stemmed, 259 raw. After: the same 648, and 4 of the 259
      # gain script stems ("Москва moscow", "ΣΑΣ σας Σ", Arabic-Indic digits
      # "١٢٣" -> "123", "Жизнь ζωή حياة"), the stems their queries already had.
      assert length(changed) == 4
    end
  end
end
