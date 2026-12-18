defmodule Engram.KeywordStore.TantivyFeedV2Test do
  # Index vnext: what a v2 generation's feed column carries (kwfeed v2,
  # `native/kwfeed`): the body exactly as v1 counts it, the heading terms
  # below the title, and the merged flag, from the one entry rule
  # (`Engram.Indexing.keyword_entry/3`). Generation 1's column is unchanged.
  use ExUnit.Case, async: true

  alias Engram.Indexing
  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Native
  alias Engram.Parsers.Markdown

  @key :binary.copy(<<7>>, 32)

  defp key, do: FeedKey.new(@key, nil)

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

  test "a v2 column holds the v1 body, the heading terms and the merged flag" do
    entries = [
      %{id: "a", text: "alpha beta beta", heads: "Setup Notes", merged: true},
      %{id: "b", terms: v1("gamma"), heads: "", merged: false},
      %{id: "c", text: "delta"}
    ]

    [{"a", a}, {"b", b}, {"c", c}] = Tantivy.feed_terms(entries, key(), 2)

    assert decode(a) == %{
             merged: true,
             body: v1("alpha beta beta"),
             heads: v1("Setup Notes"),
             pairs: ""
           }

    assert decode(b) == %{merged: false, body: v1("gamma"), heads: "", pairs: ""}
    assert decode(c).body == v1("delta")
  end

  test "while generations 1 and 2 are written, each gets its own column" do
    entries = [
      %{id: "a", text: "alpha beta", heads: "Setup", merged: true},
      %{id: "b", terms: v1("gamma"), heads: "", merged: false}
    ]

    assert Tantivy.written_terms(entries, key()) == Tantivy.feed_terms(entries, key(), 1)

    Engram.ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
    by_gen = Map.new(Tantivy.written_terms(entries, key()))
    v2 = Map.new(Tantivy.feed_terms(entries, key(), 2))

    # Generation 1 byte for byte as before; generation 2 the v2 column.
    assert by_gen["a"] == %{1 => v1("alpha beta"), 2 => v2["a"]}
    assert by_gen["b"] == %{1 => v1("gamma"), 2 => v2["b"]}

    Engram.ServiceConfig.put_override(:kwsearch_write_gens, "2")
    assert Tantivy.written_terms(entries, key()) == Tantivy.feed_terms(entries, key(), 2)
  end

  test "an empty unmerged entry is no bytes (a seed section, F3)" do
    assert [{"w", ""}] = Tantivy.feed_terms([%{id: "w", terms: <<>>}], key(), 2)
  end

  test "generation 1's column ignores heads and merged" do
    entries = [%{id: "a", text: "alpha beta", heads: "Setup", merged: true}]
    assert Tantivy.feed_terms(entries, key()) == [{"a", v1("alpha beta")}]
  end

  test "headings below the title only: the title is NameTerms' leg" do
    md = "# My Title\n\nlead text\n\n## Setup Notes\n\n" <> String.duplicate("body words ", 80)
    texts = md |> Markdown.parse("n.md") |> Enum.map(&Indexing.heading_text/1)
    assert "Setup Notes" in texts
    refute Enum.any?(texts, &String.contains?(&1, "My Title"))
    assert Indexing.heading_text(%{headings: nil}) == ""
    assert Indexing.heading_text(%{headings: ["T", "", "A", "B"]}) == "A B"
  end

  test "merged covers multi-section chunks and capped or floor groups" do
    assert Indexing.merged_chunk?(%{section_count: 2})
    assert Indexing.merged_chunk?(%{section_count: 1, merged: true})
    assert Indexing.merged_chunk?(%{floor: true})
    refute Indexing.merged_chunk?(%{section_count: 1})
    refute Indexing.merged_chunk?(%{})
  end

  test "ranking knobs go to v2 generations only, inside kwsearch's bounds" do
    assert Ranking.params(1) == %{}
    assert %{w_heading: w, m: m} = Ranking.params(2)
    refute Map.has_key?(Ranking.params(2), :m_body)
    assert w >= 0 and w <= 4
    assert m >= 1 and m <= 4
  end

  test "the body stretch reaches every generation once it leaves neutral" do
    Engram.ServiceConfig.put_override(:kwsearch_body_avg_pct, 200)
    assert Ranking.params(1) == %{m_body: 2.0}
    assert %{m_body: 2.0, m: _, w_heading: _} = Ranking.params(2)
  end
end
