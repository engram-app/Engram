defmodule Engram.KeywordStore.TantivyPairsTest do
  @moduledoc """
  Index vnext word pairs: adjacent-word pair term ids ride the kwsearch feed
  (kwfeed v2, generation 2 and up) and a search's pair fields, never the
  sparse vectors (#2281), and never a gen 1 column or request.
  """
  use ExUnit.Case, async: true

  alias Engram.KeywordIndex.QdrantSparse
  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Client
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Native

  @key :crypto.hash(:sha256, "pairs-test-key")
  @doc_text "Running shoes for trail running in the rain"

  # kwfeed v2: version, flags, then body and pairs sections.
  defp sections(<<2, flags, rest::binary>>) do
    {body, rest} = section(rest)
    {pairs, ""} = section(rest)
    %{flags: flags, body: body, pairs: pairs}
  end

  defp section(<<n::little-32, entries::binary-size(n * 8), rest::binary>>),
    do: {for(<<id::little-32, count::little-32 <- entries>>, do: {id, count}), rest}

  defp ids(entries), do: MapSet.new(entries, &elem(&1, 0))

  describe "feed columns" do
    test "a v2 column carries the chunk's word pairs; its body is the v1 column" do
      [v1] = Native.keyword_feed_terms([@doc_text], @key, :en)
      [v2] = Native.keyword_feed_terms([@doc_text], @key, :en, v2: true)

      %{flags: 0, pairs: pairs} = sections(v2)
      # run-shoe, shoe-for, for-trail, trail-run, run-in, in-the, the-rain.
      assert length(pairs) == 7
      assert Ranking.v1_of(v2) == v1
    end

    # The codec has one owner (kwfeed, through the NIF): the empty v2 doc
    # is its bytes, and a column that is not v2 is refused, never sliced.
    test "the codec helpers are kwfeed's: empty v2 bytes, v1 refused" do
      # Version, flags, then the body and pair sections (no heading section).
      assert Ranking.empty_v2() == <<2, 0, 0::little-32, 0::little-32>>
      assert Ranking.v1_of(Ranking.empty_v2()) == ""
      [v1] = Native.keyword_feed_terms([@doc_text], @key, :en)
      assert_raise ArgumentError, fn -> Ranking.v1_of(v1) end
    end

    test "one word, or none, has no pairs; CJK never pairs" do
      for text <- ["word", "", "東京都庁"] do
        [v2] = Native.keyword_feed_terms([text], @key, :en, v2: true)
        assert sections(v2).pairs == [], text
      end
    end

    test "the sparse vector is byte-identical with or without pairs" do
      texts = [@doc_text, "another chunk of text"]
      plain = QdrantSparse.encode_documents(texts, @key, 10.0, :en, feed: true)
      paired = QdrantSparse.encode_documents(texts, @key, 10.0, :en, feed: :v2)

      for {{sparse, len, v1}, {sparse2, len2, v2}} <- Enum.zip(plain, paired) do
        assert {sparse, len} == {sparse2, len2}
        assert Ranking.v1_of(v2) == v1
        assert sections(v2).pairs != []
      end
    end

    test "a gen 1 feed key makes v1 columns (pairs never reach gen 1)" do
      Engram.ServiceConfig.put_override(:keyword_feed, true)

      key = FeedKey.new(@key, {:en, :en})
      assert key.gens == [1]
      refute FeedKey.v2?(key)
      assert FeedKey.feed_mode(key) == true
      [{"p", col}] = Tantivy.feed_terms([%{id: "p", text: @doc_text}], key)
      assert [col] == Native.keyword_feed_terms([@doc_text], @key, :en)
    end

    test "gens 1 and 2: one encode, gen 1 today's bytes, gen 2 v2 with pairs" do
      key = %FeedKey{filter_key: @key, language: :en, gens: [1, 2]}
      assert FeedKey.feed_mode(key) == :v2
      [v1] = Native.keyword_feed_terms([@doc_text], @key, :en)

      [{"p", %{1 => ^v1, 2 => v2}}] = Tantivy.feed_terms([%{id: "p", text: @doc_text}], key)
      assert length(sections(v2).pairs) == 7

      # A column the sparse encode already counted (v2) splits the same way.
      [{"q", %{1 => ^v1, 2 => ^v2}}] = Tantivy.feed_terms([%{id: "q", terms: v2}], key)

      # A seed section's empty terms: empty v1, an empty v2 doc.
      assert [{"s", %{1 => "", 2 => empty}}] = Tantivy.feed_terms([%{id: "s", terms: ""}], key)
      assert sections(empty) == %{flags: 0, body: [], pairs: []}

      # One generation named (a bulk load): that format alone.
      [{"p", ^v2}] = Tantivy.feed_terms([%{id: "p", text: @doc_text}], %{key | gens: [2]})
    end
  end

  describe "query pairs" do
    test "quoted pairs first, then adjacent ones, all found in the document" do
      [v2] = Native.keyword_feed_terms([@doc_text], @key, :en, v2: true)
      doc = ids(sections(v2).pairs)

      %{quoted: [q], adjacent: adjacent} =
        Native.keyword_query_pairs(~s("running shoes" for trail), @key, :en, ["running shoes"])

      # Stemmed, so the query's inflection meets the document's.
      assert MapSet.member?(doc, q)
      assert length(adjacent) == 2 and Enum.all?(adjacent, &MapSet.member?(doc, &1))
      refute q in adjacent
    end

    test "a long query sends at most 16 pairs, and one word sends none" do
      long = Enum.map_join(1..100, " ", &"w#{&1}")
      %{quoted: q, adjacent: a} = Native.keyword_query_pairs(long, @key, nil, [])
      assert q == [] and length(a) == 16
      assert Native.keyword_query_pairs("one", @key, :en, []) == %{quoted: [], adjacent: []}
    end

    test "a gen 1 read adds no pairs to the query; a gen 2 read does" do
      sparse = %{indices: [1], values: [1.0]}
      assert Tantivy.with_query_pairs(sparse, "two words", @key, :en) == sparse

      Engram.ServiceConfig.put_override(:kwsearch_read_gen, 2)

      assert %{pairs: %{quoted: [], adjacent: [_]}} =
               Tantivy.with_query_pairs(sparse, "two words", @key, :en)
    end
  end

  describe "request pair fields" do
    @pairs %{quoted: [7], adjacent: [8, 9]}

    test "gen 2 sends both kinds at their weights; gen 1 sends nothing" do
      assert Ranking.pair_fields(@pairs, 1) == %{}
      assert Ranking.pair_fields(nil, 2) == %{}

      assert Ranking.pair_fields(@pairs, 2) == %{
               pairs_quoted: [7],
               w_quoted: 2.0,
               pairs_adjacent: [8, 9],
               w_adjacent: 0.15
             }
    end

    test "a weight of 0 drops that kind; overrides retune without a deploy" do
      Engram.ServiceConfig.put_override(:kwsearch_w_adjacent_pct, 0)
      Engram.ServiceConfig.put_override(:kwsearch_w_quoted_pct, 150)
      assert Ranking.pair_fields(@pairs, 2) == %{pairs_quoted: [7], w_quoted: 1.5}
    end

    test "a gen 1 search body never names a pair field (kwsearch refuses unknown fields)" do
      test_pid = self()

      Engram.ServiceConfig.put_override(:kwsearch,
        url: "http://kwsearch.test",
        allow_http: true,
        token_keys: ["test-token-key-0123456789abcdef01234567"]
      )

      Engram.ServiceConfig.put_override(:kwsearch_req_options,
        plug: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:body, Jason.decode!(body)})

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"hits":[]}))
        end
      )

      assert {:ok, []} =
               Client.search(
                 "00000000-0000-4000-8000-000000000001",
                 ["00000000-0000-4000-8000-000000000002"],
                 [1],
                 pairs: @pairs
               )

      # Gen 1 takes only the body stretch (default 160, `Ranking.field_params/1`),
      # never a pair field; at neutral 100 its body is today's, key for key.
      assert_received {:body, body}
      assert Map.keys(body) |> Enum.sort() == ["gen", "limit", "m_body", "terms"]

      Engram.ServiceConfig.put_override(:kwsearch_body_avg_pct, 100)

      assert {:ok, []} =
               Client.search(
                 "00000000-0000-4000-8000-000000000001",
                 ["00000000-0000-4000-8000-000000000002"],
                 [1],
                 pairs: @pairs
               )

      assert_received {:body, body}
      assert Map.keys(body) |> Enum.sort() == ["gen", "limit", "terms"]
      Engram.ServiceConfig.put_override(:kwsearch_body_avg_pct, 160)

      # Reading gen 2 (written, so readable): the pair fields at their weights.
      Engram.ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      Engram.ServiceConfig.put_override(:kwsearch_read_gen, 2)

      search = fn ->
        Client.search(
          "00000000-0000-4000-8000-000000000001",
          ["00000000-0000-4000-8000-000000000002"],
          [1],
          pairs: @pairs
        )
      end

      assert {:ok, []} = search.()
      assert_received {:body, body}

      assert body == %{
               "gen" => 2,
               "terms" => [1],
               "limit" => 5,
               "pairs_quoted" => [7],
               "w_quoted" => 2.0,
               "pairs_adjacent" => [8, 9],
               "w_adjacent" => 0.15,
               # Gen 2's body stretches (`Ranking.field_params/1`).
               "m" => 1.6,
               "m_body" => 1.6
             }
    end
  end
end
