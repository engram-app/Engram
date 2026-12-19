defmodule Engram.KeywordStore.TantivyFeedV2Test do
  # Index vnext: a gen 2 feed column (kwfeed v2, `native/kwfeed`) carries
  # the chunk's heading terms below the title and its merged flag, from the
  # one entry rule (`Engram.Indexing.keyword_entry/3`), next to the body
  # and pairs. Gen 1's column stays the v1 body, byte for byte.
  use ExUnit.Case, async: true

  alias Engram.Indexing
  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Native
  alias Engram.Parsers.Markdown
  alias Engram.ServiceConfig

  @key :binary.copy(<<7>>, 32)

  defp key(gens), do: %FeedKey{filter_key: @key, gens: gens}

  # Test-side reader of the v2 layout: version, flags, then three counted
  # sections of (u32 term, u32 count).
  defp decode(<<2, flags, rest::binary>>) do
    {body, rest} = section(rest)
    {heads, rest} = section(rest)
    {pairs, ""} = section(rest)
    %{merged: flags == 1, body: body, heads: heads, pairs: pairs}
  end

  defp section(<<n::little-32, rest::binary>>) do
    <<sec::binary-size(n * 8), rest::binary>> = rest
    {sec, rest}
  end

  defp v1(text), do: hd(Native.keyword_feed_terms([text], @key, nil))

  test "a gen 2 column holds the heading terms and the merged flag" do
    entries = [
      %{id: "a", text: "alpha beta beta", heads: "Setup Notes", merged: true},
      %{id: "b", text: "gamma", heads: "", merged: false},
      %{id: "c", text: "delta"}
    ]

    [{"a", a}, {"b", b}, {"c", c}] = Tantivy.feed_terms(entries, key([2]))
    plain = Map.new(Tantivy.feed_terms(Enum.map(entries, &Map.take(&1, [:id, :text])), key([2])))

    assert %{merged: true, body: body, heads: heads} = decode(a)
    assert body == v1("alpha beta beta")
    assert heads == v1("Setup Notes")
    # Body and pairs exactly as without fields; no fields, no change.
    assert Map.take(decode(a), [:body, :pairs]) == Map.take(decode(plain["a"]), [:body, :pairs])
    assert b == plain["b"] and c == plain["c"]
    assert decode(b).merged == false
  end

  test "while gens 1 and 2 are written, gen 1 keeps the v1 body byte for byte" do
    entries = [%{id: "a", text: "alpha beta", heads: "Setup", merged: true}]
    [{"a", %{1 => g1, 2 => g2}}] = Tantivy.feed_terms(entries, key([1, 2]))
    assert g1 == v1("alpha beta")
    assert decode(g2).merged and decode(g2).heads == v1("Setup")
    assert Tantivy.feed_terms(entries, key([1])) == [{"a", v1("alpha beta")}]
  end

  test "a seed section stays empty: no fields" do
    [{"w", w}] = Tantivy.feed_terms([%{id: "w", terms: <<>>}], key([2]))
    assert decode(w) == %{merged: false, body: "", heads: "", pairs: ""}
  end

  test "headings below the title only: the title is NameTerms' leg" do
    md = "# My Title\n\nlead text\n\n## Setup Notes\n\n" <> String.duplicate("body words ", 80)
    texts = md |> Markdown.parse("n.md") |> Enum.map(&Indexing.heading_text/1)
    assert "Setup Notes" in texts
    refute Enum.any?(texts, &String.contains?(&1, "My Title"))
    assert Indexing.heading_text(%{headings: nil}) == ""
    # The chunker's list is the one source: no second derivation from the
    # heading path in Elixir (it disagreed on a body heading equal to the
    # title).
    assert Indexing.heading_text(%{headings: ["T", "A"]}) == ""
    assert Indexing.heading_text(%{section_headings: ["A", "B"]}) == "A B"
  end

  test "merged covers multi-section chunks and capped or floor groups" do
    assert Indexing.merged_chunk?(%{section_count: 2})
    assert Indexing.merged_chunk?(%{section_count: 1, merged: true})
    assert Indexing.merged_chunk?(%{floor: true})
    refute Indexing.merged_chunk?(%{section_count: 1})
    refute Indexing.merged_chunk?(%{})
  end

  test "field knobs: gen 2 gets heading weight and merged stretch, inside kwsearch's bounds" do
    assert Ranking.field_params(1) == %{}
    assert %{w_heading: w, m: m} = Ranking.field_params(2)
    refute Map.has_key?(Ranking.field_params(2), :m_body)
    assert w >= 0 and w <= 4
    assert m >= 1 and m <= 4
  end

  test "the body stretch reaches every generation once it leaves neutral" do
    ServiceConfig.put_override(:kwsearch_body_avg_pct, 200)
    assert Ranking.field_params(1) == %{m_body: 2.0}
    assert %{m_body: 2.0, m: _, w_heading: _} = Ranking.field_params(2)
  end
end
