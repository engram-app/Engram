defmodule Engram.KeywordStore.TantivyFeedV2Test do
  # Index vnext: a gen 2 feed column (kwfeed v2, `native/kwfeed`) carries
  # the chunk's merged flag, from the one entry rule
  # (`Engram.Indexing.keyword_entry/3`), next to the body and pairs. No
  # heading section (quality gate 2026-12-18). Gen 1's column stays the v1
  # body, byte for byte.
  use ExUnit.Case, async: true

  alias Engram.Indexing
  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Native
  alias Engram.ServiceConfig

  @key :binary.copy(<<7>>, 32)

  defp key(gens), do: %FeedKey{filter_key: @key, gens: gens}

  # Test-side reader of the v2 layout: version, flags, then two counted
  # sections of (u32 term, u32 count). A third section fails the match.
  defp decode(<<2, flags, rest::binary>>) do
    {body, rest} = section(rest)
    {pairs, ""} = section(rest)
    %{merged: flags == 1, body: body, pairs: pairs}
  end

  defp section(<<n::little-32, sec::binary-size(n * 8), rest::binary>>), do: {sec, rest}

  defp v1(text), do: hd(Native.keyword_feed_terms([text], @key, nil))

  test "a gen 2 column holds body, pairs and the merged flag, no headings" do
    entries = [
      %{id: "a", text: "alpha beta beta", merged: true},
      %{id: "b", text: "gamma", merged: false},
      %{id: "c", text: "delta"}
    ]

    [{"a", a}, {"b", b}, {"c", c}] = Tantivy.feed_terms(entries, key([2]))
    plain = Map.new(Tantivy.feed_terms(Enum.map(entries, &Map.take(&1, [:id, :text])), key([2])))

    assert %{merged: true, body: body} = decode(a)
    assert body == v1("alpha beta beta")
    # Body and pairs exactly as without the flag; no flag, no change.
    assert Map.take(decode(a), [:body, :pairs]) == Map.take(decode(plain["a"]), [:body, :pairs])
    assert b == plain["b"] and c == plain["c"]
    assert decode(b).merged == false
  end

  test "while gens 1 and 2 are written, gen 1 keeps the v1 body byte for byte" do
    entries = [%{id: "a", text: "alpha beta", merged: true}]
    [{"a", %{1 => g1, 2 => g2}}] = Tantivy.feed_terms(entries, key([1, 2]))
    assert g1 == v1("alpha beta")
    assert decode(g2).merged
    assert Tantivy.feed_terms(entries, key([1])) == [{"a", v1("alpha beta")}]
  end

  test "a seed section stays empty: no flag" do
    [{"w", w}] = Tantivy.feed_terms([%{id: "w", terms: <<>>}], key([2]))
    assert decode(w) == %{merged: false, body: "", pairs: ""}
  end

  test "kwfeed_merged sets only the flag and refuses a non-v2 column" do
    plain = Ranking.empty_v2()
    assert Native.kwfeed_merged(plain) == <<2, 1>> <> binary_part(plain, 2, byte_size(plain) - 2)
    assert_raise ArgumentError, fn -> Native.kwfeed_merged(v1("alpha")) end
  end

  test "merged covers multi-section chunks and capped or floor groups" do
    assert Indexing.merged_chunk?(%{section_count: 2})
    assert Indexing.merged_chunk?(%{section_count: 1, merged: true})
    assert Indexing.merged_chunk?(%{floor: true})
    refute Indexing.merged_chunk?(%{section_count: 1})
    refute Indexing.merged_chunk?(%{})
  end

  # Defaults from the gen-2 quality gate (reports/2026-12-18-kwsearch-gen2-
  # quality-gate.md, held out): pairs quoted 2.0 / adjacent 0.15, both
  # stretches 1.6, no heading knob. Gen 2 reads only: a gen 1 body stays
  # today's, so an app deploy ahead of kwsearch never sends a field the old
  # binary refuses (400, a keyword fallback on every search).
  test "default knobs: the quality gate's values, gen 2 only" do
    assert Ranking.weights() == %{quoted: 2.0, adjacent: 0.15}
    assert Ranking.field_params(1) == %{}
    assert Ranking.field_params(2) == %{m: 1.6, m_body: 1.6}
  end

  test "the body stretch never reaches a gen 1 body, at any value" do
    ServiceConfig.put_override(:kwsearch_body_avg_pct, 100)
    assert Ranking.field_params(1) == %{}
    assert Ranking.field_params(2) == %{m: 1.6}
    ServiceConfig.put_override(:kwsearch_body_avg_pct, 200)
    assert Ranking.field_params(1) == %{}
    assert Ranking.field_params(2) == %{m: 1.6, m_body: 2.0}
  end
end
