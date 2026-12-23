defmodule Engram.Search.FusionTest do
  use ExUnit.Case, async: true

  alias Engram.Search.Fusion
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  defp hit(id, score), do: %{id: id, score: score}
  defp ids(fused), do: Enum.map(fused, & &1.id)

  test "empty legs fuse to []" do
    assert Fusion.rrf([], 2) == []
    assert Fusion.rrf([[], []], 2) == []
  end

  test "rank 0 in both legs scores 1/2 + 1/2" do
    assert [%{id: "a", score: 1.0}] = Fusion.rrf([[hit("a", 0.9)], [hit("a", 7.0)]], 2)
  end

  test "a sparse-only rank-0 point (0.5) beats a both-leg point at ranks 3 and 3 (0.4)" do
    dense = [hit("d0", 0.9), hit("d1", 0.8), hit("d2", 0.7), hit("both", 0.6)]
    sparse = [hit("solo", 9.0), hit("s1", 8.0), hit("s2", 7.0), hit("both", 6.0)]

    fused = Fusion.rrf([dense, sparse], 2)
    by_id = Map.new(fused, &{&1.id, &1.score})

    assert by_id["solo"] == 0.5
    assert_in_delta by_id["both"], 0.4, 1.0e-12
    assert Enum.find_index(fused, &(&1.id == "solo")) < Enum.find_index(fused, &(&1.id == "both"))
  end

  test "ties break by best rank asc, then id asc, on every input order" do
    # Each point is rank 0 in one leg: all fuse to 0.5, all best rank 0.
    legs = [
      [hit("b", 0.3)],
      [hit("c", 0.9)],
      [hit("a", 0.3)]
    ]

    for _ <- 1..100 do
      assert legs |> Enum.shuffle() |> Fusion.rrf(2) |> ids() == ["a", "b", "c"]
    end
  end

  # Dense scores are cosine (<= 1), sparse are BM25 (2 to 20). A tie-break on
  # raw scores handed every cross-leg tie to the keyword point, the top
  # result included. Rank is the one scale both legs share.
  test "a dense rank-0 vs sparse rank-0 tie ignores the raw scores" do
    dense = [hit("sem-best", 0.82), hit("d2", 0.80)]
    sparse = [hit("kw-best", 7.4), hit("s2", 6.0)]
    rescaled = Enum.map(sparse, &%{&1 | score: &1.score / 1000})

    expected = ["kw-best", "sem-best", "d2", "s2"]
    assert ids(Fusion.rrf([dense, sparse], 2)) == expected
    assert ids(Fusion.rrf([dense, rescaled], 2)) == expected
    assert ids(Fusion.rrf([sparse, dense], 2)) == expected
  end

  test "both-leg points: equal fused and best rank fall to id; a better best rank wins first" do
    # x: dense 0 + sparse 1; y: dense 1 + sparse 0. Same fused, same best rank.
    dense = [hit("x", 0.5), hit("y", 0.4)]
    sparse = [hit("y", 3.0), hit("x", 2.0)]

    for _ <- 1..100 do
      assert [dense, sparse] |> Enum.shuffle() |> Fusion.rrf(2) |> ids() == ["x", "y"]
    end

    # zz: dense 0 + sparse 4 (1/2 + 1/6); aa: dense 1 + sparse 1 (1/3 + 1/3).
    # Both fuse to 2/3; zz's best rank is 0, aa's is 1, so zz wins over the
    # smaller id.
    dense = [hit("zz", 0.9), hit("aa", 0.8)]
    sparse = [hit("s0", 9.0), hit("aa", 8.0), hit("s2", 7.0), hit("s3", 6.0), hit("zz", 5.0)]
    fused = Fusion.rrf([dense, sparse], 2)
    by_id = Map.new(fused, &{&1.id, &1.score})

    assert by_id["zz"] == by_id["aa"]
    assert Enum.take(ids(fused), 2) == ["zz", "aa"]
  end

  test "keeps the first leg's map for a point, with the fused score" do
    dense = [%{id: "a", score: 0.9, vector: [0.1]}]
    sparse = [%{id: "a", score: 4.0}]
    assert [%{id: "a", score: 1.0, vector: [0.1]}] = Fusion.rrf([dense, sparse], 2)
  end

  describe "hybrid/2 (dense + keyword, weighted by query shape)" do
    # Tuned on 542 labeled queries, 50/50 held out (reports/2026-12-18-kwsearch-hybrid-quality.md):
    # equal weights let a weak keyword rank 0 tie the dense top hit, which cost natural queries.

    test "a natural query: the dense top hit beats a keyword-only top hit" do
      query = "how do I keep my notes in sync across devices"
      dense = [hit("dense-top", 0.81), hit("d1", 0.80)]
      keyword = [hit("a-kw-top", 7.0), hit("k1", 6.0)]

      assert Fusion.shape(query) == :natural

      assert [dense, keyword] |> Fusion.hybrid(Fusion.shape(query)) |> ids() |> hd() ==
               "dense-top"

      # The old equal weights tie the two at 1/2 and the id hands it to the keyword hit.
      assert [dense, keyword] |> Fusion.rrf(2) |> ids() |> hd() == "a-kw-top"
    end

    test "an identifier query: the keyword-only top hit beats a dense top hit the keyword leg ranks 3rd" do
      query = "how do I set TERMS_VERSION"
      dense = [hit("dense-top", 0.81), hit("d1", 0.80)]
      keyword = [hit("exact-hit", 9.0), hit("k1", 8.0), hit("k2", 7.0), hit("dense-top", 6.0)]

      assert Fusion.shape(query) == :exact

      assert [dense, keyword] |> Fusion.hybrid(Fusion.shape(query)) |> ids() |> hd() ==
               "exact-hit"

      # The old equal weights: dense-top 1/2 + 1/5 beats exact-hit 1/2.
      assert [dense, keyword] |> Fusion.rrf(2) |> ids() |> hd() == "dense-top"
    end

    test "the keyword weight is a runtime override (equal weights restore the old order)" do
      ServiceConfig.put_override(:fusion_keyword_weight_pct, 100)
      dense = [hit("dense-top", 0.81)]
      keyword = [hit("a-kw-top", 7.0)]
      assert [dense, keyword] |> Fusion.hybrid(:natural) |> ids() == ["a-kw-top", "dense-top"]
    end

    test "Qdrant.fuse/4 weights the legs by the search's :fusion_shape" do
      pt = fn id -> %{qdrant_id: id, score: 0.0} end
      dense = Enum.map(["dense-top", "d1"], pt)
      keyword = Enum.map(["exact-hit", "k1", "k2", "dense-top"], pt)

      top = fn opts ->
        {:ok, [first | _]} = Qdrant.fuse(nil, [dense, keyword], 10, opts)
        first.qdrant_id
      end

      assert top.(fusion_shape: :exact) == "exact-hit"
      assert top.(fusion_shape: :natural) == "dense-top"
      assert top.([]) == "dense-top"
    end

    test "Qdrant.fuse/4 marks the hits only the dense leg returned, when asked" do
      pt = fn id -> %{qdrant_id: id, score: 0.0} end
      legs = [Enum.map(["both", "d1"], pt), Enum.map(["both", "k1"], pt)]

      marked = fn legs, opts ->
        {:ok, hits} = Qdrant.fuse(nil, legs, 10, opts)
        for %{dense_only: true, qdrant_id: id} <- hits, do: id
      end

      assert marked.(legs, mark_dense_only: true) == ["d1"]
      assert marked.(legs, []) == []
      # The keyword leg failed: its silence says nothing about a hit.
      assert marked.([hd(legs)], mark_dense_only: true) == []
    end

    test "one leg (the keyword leg failed) fuses with the dense weight only" do
      dense = [hit("a", 0.9), hit("b", 0.8)]
      assert [dense] |> Fusion.hybrid(:natural) |> ids() == ["a", "b"]
    end
  end

  describe "shape/1" do
    test "quoted, one word, or an identifier-like word is :exact" do
      for q <- [
            ~s("read more naturally"),
            "Mixpanel",
            "postgresql.conf",
            "how do I use --sliding-window",
            "what is withFormik",
            "what is current_status",
            "KeyProvider.AwsKms.unwrap_dek/2",
            "voyage4 limits"
          ],
          do: assert(Fusion.shape(q) == :exact, q)
    end

    test "plain multi-word text is :natural, hyphens and capitals included" do
      for q <- [
            "authenticator app second factor setup",
            "signing in to github with two-factor authentication",
            "REST endpoint to list all codespaces",
            "Vimium Vomnibar",
            "",
            ~s(an "unbalanced quote)
          ],
          do: assert(Fusion.shape(q) == :natural, q)
    end

    # Sentence punctuation is prose: a question typed as a sentence (MCP
    # agents send many) must not fuse at the exact weight (4x the keyword
    # leg's natural weight) because of its full stop or colon.
    test "a word's closing sentence punctuation does not make it an identifier" do
      for q <- [
            "how do I keep my notes in sync across devices.",
            "Meeting notes: budget review",
            "what did we decide about pricing?",
            "notes from the offsite (planning)"
          ],
          do: assert(Fusion.shape(q) == :natural, q)

      for q <- ["open postgresql.conf.", "where is lib/engram/search.ex?", "set TERMS_VERSION."],
          do: assert(Fusion.shape(q) == :exact, q)
    end
  end
end
