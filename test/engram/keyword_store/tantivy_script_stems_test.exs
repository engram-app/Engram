defmodule Engram.KeywordStore.TantivyScriptStemsTest do
  @moduledoc """
  kwsearch index vnext (gen 2) stemmers, and that gen 1 never changes.

  A note with no Latin-script language (`LangDetect.detect/1` is nil for
  any text without a Latin letter) is indexed raw in gen 1, yet a query
  always has a language (`LangDetect.for_query/1` falls back to `:en`), and
  the tokenizer stems a Cyrillic, Greek or Arabic token by its script
  whenever some language is set. So a query's stems never met a doc's. Gen 2
  feeds such a note with the script-only rule, and confident Malay with the
  Indonesian stemmer (`LangDetect.detect_gens/1`); gen 1 and the sparse
  store keep today's tokens.
  """
  use ExUnit.Case, async: true

  alias Engram.KeywordIndex.LangDetect
  alias Engram.KeywordIndex.QdrantSparse
  alias Engram.KeywordIndex.Tokenizer
  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Native
  alias Engram.Test.GoldenFixture

  @key :binary.copy(<<7>>, 32)
  @golden "test/support/fixtures/lang_detect_golden.json"

  # The note's own language decision (what `Indexing.note_languages/1` asks).
  defp key(text, gens), do: key_for(LangDetect.detect_gens(text), gens)

  defp key_for({language, vnext}, gens),
    do: %FeedKey{filter_key: @key, language: language, vnext_language: vnext, gens: gens}

  defp column(text, gens) do
    [{"p", column}] = Tantivy.feed_terms([%{id: "p", text: text}], key(text, gens))
    column
  end

  defp v1_dims(column),
    do: for(<<d::little-32, _::little-32 <- column>>, into: MapSet.new(), do: d)

  defp sections(<<2, _flags, rest::binary>>) do
    {body, rest} = section(rest)
    {_headings, rest} = section(rest)
    {pairs, ""} = section(rest)
    %{body: body, pairs: pairs}
  end

  defp section(<<n::little-32, entries::binary-size(n * 8), rest::binary>>),
    do: {for(<<id::little-32, _::little-32 <- entries>>, into: MapSet.new(), do: id), rest}

  # The search path's own query encode (`Engram.Search.sparse_query/2` and
  # `Tantivy.with_query_pairs/4`) for the terms a gen 2 read sends.
  defp query_terms(query) do
    {language, vnext} = LangDetect.for_query_gens(query)
    indices = QdrantSparse.encode_query(query, @key, vnext).indices
    gen1 = QdrantSparse.encode_query(query, @key, language).indices
    pairs = Native.keyword_query_pairs(query, @key, vnext, [])
    %{gen1: MapSet.new(gen1), gen2: MapSet.new(indices), pairs: MapSet.new(pairs.adjacent)}
  end

  for {script, doc, query} <- [
        {"Russian", "Московские библиотеки открылись после ремонта", "библиотека открылась"},
        {"Arabic", "المكتبات العامة مفتوحة اليوم", "مكتبة عامة"},
        {"Greek", "Οι βιβλιοθήκες άνοιξαν σήμερα", "βιβλιοθήκη άνοιξε"}
      ] do
    test "a #{script} doc and query share stemmed terms and pairs in gen 2, not gen 1" do
      doc = unquote(doc)
      q = query_terms(unquote(query))
      assert LangDetect.detect(doc) == nil, "no Latin-script language: indexed raw in gen 1"
      assert {nil, :script} = LangDetect.detect_gens(doc)

      # Different inflections: no raw token in common, only the stem.
      assert MapSet.disjoint?(v1_dims(column(doc, [1])), q.gen1), "gen 1 must stay as it was"

      gen2 = sections(column(doc, [2]))
      refute MapSet.disjoint?(gen2.body, q.gen2)
      # Pairs in phrase form: the doc's script stems meet the query's.
      refute MapSet.disjoint?(gen2.pairs, q.pairs)

      # Without the script stemmer (raw phrase forms) no pair would meet.
      [raw_v2] = Native.keyword_feed_terms([doc], @key, nil, v2: true)
      assert MapSet.disjoint?(sections(raw_v2).pairs, q.pairs)
    end
  end

  test "a no-language note while both are written: gen 1's bytes are today's, encoded on their own" do
    doc = "Московские библиотеки открылись"

    [{"p", %{1 => gen1, 2 => gen2}}] =
      Tantivy.feed_terms([%{id: "p", text: doc}], key(doc, [1, 2]))

    assert [gen1] == Native.keyword_feed_terms([doc], @key, nil)
    assert [gen2] == Native.keyword_feed_terms([doc], @key, :script, v2: true)
    # Not gen 2's body section: that one holds the script stems.
    assert Ranking.v1_of(gen2) != gen1
    assert MapSet.subset?(v1_dims(gen1), sections(gen2).body)
  end

  test "a note with a language keeps one encode: gen 1 is gen 2's body section" do
    doc = "the deployment process was tested today, библиотеки"
    assert FeedKey.one_language?(key(doc, [1, 2]))

    [{"p", %{1 => gen1, 2 => gen2}}] =
      Tantivy.feed_terms([%{id: "p", text: doc}], key(doc, [1, 2]))

    assert gen1 == Ranking.v1_of(gen2)
    assert [gen1] == Native.keyword_feed_terms([doc], @key, :en)
  end

  test "counted terms are reused only where the language is theirs; seed terms stay empty" do
    en = key_for({:en, :en}, [1])
    counted = Native.keyword_feed_terms(["ferritin"], @key, :en) |> hd()
    assert [{"p", ^counted}] = Tantivy.feed_terms([%{id: "p", terms: counted}], en)

    raw = key_for({nil, :script}, [1, 2])
    refute FeedKey.one_language?(raw)
    assert FeedKey.one_language?(%{raw | gens: [1]})
    empty_v2 = Ranking.empty_v2()
    assert [{"s", %{1 => "", 2 => ^empty_v2}}] = Tantivy.feed_terms([%{id: "s", terms: ""}], raw)
  end

  describe "Malay as Indonesian, gen 2 only" do
    @malay "pelaksanaan telah diuji hari ini dan tiada apa yang rosak"

    test "a confident Malay note gets the id stemmer in gen 2 and stays raw in gen 1" do
      assert LangDetect.detect_gens(@malay) == {nil, :id}

      assert v1_dims(column(@malay, [1])) ==
               v1_dims(hd(Native.keyword_feed_terms([@malay], @key, nil)))

      [id_v2] = Native.keyword_feed_terms([@malay], @key, :id, v2: true)
      assert column(@malay, [2]) == id_v2
    end

    test "a Malay query stems as id for a gen 2 read, and keeps :en for gen 1 and the sparse store" do
      assert LangDetect.for_query_gens(@malay) == {:en, :id}
      assert LangDetect.for_query_gens("the deployment process was tested today") == {:en, :en}
      assert LangDetect.for_query_gens("библиотека") == {:en, :en}
      # Doc stems (`pelaksana`) meet the query's only in gen 2.
      q = query_terms("pelaksanaan diuji")
      refute MapSet.disjoint?(sections(column(@malay, [2])).body, q.gen2)
    end

    test "Malay under the 0.60 floor stays script-only (raw for Latin text)" do
      code = "# A Radix menu item that opens an inline editor needs `modal"
      assert LangDetect.detect_gens(code) == {nil, :script}
    end
  end

  test "the script-only rule stems no Latin token and leaves CJK as bigrams" do
    # tokenizer.rs SCRIPT_ONLY: a code with no Snowball algorithm.
    refute "script" in Native.stem_languages()

    for text <- ["café grazie running shoes", "foo_bar(baz) -> qux", "東京都庁"],
        do: assert(Tokenizer.tokens(text, :script) == Tokenizer.tokens(text, nil), text)
  end

  # 907 real texts. Gen 2 keeps every gen 1 stemmer; of the raw ones, the
  # confident Malay ones take id and the rest script-only, which changes the
  # tokens of only those with a Cyrillic, Greek or Arabic letter.
  test "golden set: gen 1 unchanged, gen 2 counts pinned" do
    golden = GoldenFixture.read!(@golden)
    script = ~r/[\x{0370}-\x{03FF}\x{0400}-\x{04FF}\x{0600}-\x{06FF}\x{0750}-\x{077F}]/u

    gens =
      for %{"text" => text, "new" => want} <- golden,
          do: {text, want, LangDetect.detect_gens(text)}

    assert Enum.all?(gens, fn {_, want, {gen1, _}} -> (gen1 && Atom.to_string(gen1)) == want end)
    assert Enum.count(gens, fn {_, _, {gen1, _}} -> gen1 end) == 648
    assert Enum.all?(gens, fn {_, _, {gen1, gen2}} -> gen1 == nil or gen2 == gen1 end)

    raw = for {text, _, {nil, gen2}} <- gens, do: {text, gen2}
    assert length(raw) == 259
    malay = for {text, :id} <- raw, do: text

    assert Enum.sort(malay) == [
             "pelaksanaan telah diuji hari ini dan tiada apa yang rosak",
             "penerapan diuji hari ini dan tidak ada yang rusak"
           ]

    changed =
      for {text, :script} <- raw,
          Tokenizer.tokens(text, :script) != Tokenizer.tokens(text, nil),
          do: text

    # "Москва moscow", "ΣΑΣ σας Σ", Arabic-Indic digits "١٢٣" -> "123", "Жизнь ζωή حياة".
    assert length(changed) == 4
    assert Enum.all?(changed, &(&1 =~ script))
  end
end
