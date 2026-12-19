defmodule Engram.Search.Fusion do
  @moduledoc """
  Reciprocal rank fusion of ranked search legs, done here rather than by
  Qdrant's server-side `fusion: "rrf"`.

  Qdrant breaks fused-score ties in no fixed order, so the same query over
  the same index could return a different page (ties are common: a point at
  rank r in one leg ties every other point at rank r in one leg). Here a tie
  breaks by the point's best (lowest) rank in any leg, then by id, so the
  order is a pure function of the legs. Never by raw score: dense scores are
  cosine (at most 1) and keyword scores BM25 (2 to 20), so a score tie-break
  hands every cross-leg tie to the keyword point.
  """

  alias Engram.ServiceConfig

  # Tuned on 542 labeled queries with a 50/50 held-out split
  # (reports/2026-12-18-kwsearch-hybrid-quality.md, "Fusion tuning"): k 2 beat
  # 5 to 60 for both shapes. A natural-shaped query fuses the keyword leg at
  # half the dense leg's weight (equal weights let a weak keyword rank 0 tie
  # the dense top hit); an exact-shaped one (`shape/1`) at twice it. Held out:
  # nDCG@10 +5.0% overall, +4.1% natural, +7.0% exact. Each is a runtime
  # override (`Engram.ServiceConfig.Overrides`), so prod retunes without a deploy.
  @rrf_k 2
  @keyword_weight_pct 50
  @exact_keyword_weight_pct 200

  # Identifier-like word: path, file, dotted or namespaced name, flag,
  # camelCase, or letters next to digits. A plain hyphen does not count
  # ("two-factor" is natural text).
  @identifier ~r/[_.\/:\\#@$]|^-{1,2}\w|[a-z][A-Z]|[A-Za-z]\d|\d[A-Za-z]/u

  # Sentence punctuation closing a word ("passwords.", "Notes:", "sync?") is
  # prose, not part of an identifier: dropped before the test above, so a
  # natural question that ends in a full stop stays natural.
  @closing_punct ~r/[.,;:!?)\]"']+$/u

  @type shape :: :natural | :exact

  @type hit :: %{
          required(:id) => term(),
          required(:score) => number(),
          optional(atom()) => term()
        }

  @doc """
  Fuses `legs` (each ranked best first) by `1 / (k + rank)`, rank zero-based,
  summed over the legs a point appears in. Sorted by fused score desc, then
  best rank asc, then id asc. A point keeps the map of the first leg it
  appears in, with `:score` replaced by the fused score.
  """
  @spec rrf([[hit()]], pos_integer()) :: [hit()]
  def rrf(legs, k) when is_list(legs) and is_integer(k) and k > 0,
    do: rrf(legs, k, List.duplicate(1, length(legs)))

  @doc "The RRF k every fusion uses (dense + keyword, and the name leg's)."
  @spec k() :: pos_integer()
  def k, do: ServiceConfig.get(:fusion_rrf_k, @rrf_k)

  @doc """
  The query's shape for `hybrid/2`: `:exact` when it holds a balanced quoted
  phrase, is one word, or has an identifier-like word; else `:natural`.
  Linear in the query's length, no index read.
  """
  @spec shape(term()) :: shape()
  def shape(query) when is_binary(query) do
    words = String.split(query)

    cond do
      Engram.KeywordIndex.quoted_phrases(query) != [] -> :exact
      length(words) == 1 -> :exact
      Enum.any?(words, &identifier?/1) -> :exact
      true -> :natural
    end
  end

  def shape(_query), do: :natural

  defp identifier?(word),
    do: Regex.match?(@identifier, String.replace(word, @closing_punct, ""))

  @doc """
  `[dense, keyword]` leg weights for a query `shape/1`. The dense leg is 1.0;
  only the ratio matters (every later step reads ranks or min-max scores).
  """
  @spec hybrid_weights(shape()) :: [float(), ...]
  def hybrid_weights(:exact),
    do: [
      1.0,
      ServiceConfig.get(:fusion_exact_keyword_weight_pct, @exact_keyword_weight_pct) / 100
    ]

  def hybrid_weights(:natural),
    do: [1.0, ServiceConfig.get(:fusion_keyword_weight_pct, @keyword_weight_pct) / 100]

  @doc """
  Fuses the hybrid legs `[dense]` or `[dense, keyword]` (the keyword leg can
  fail on its own) by `rrf/3` at `k/0` with `hybrid_weights/1`.
  """
  @spec hybrid([[hit()]], shape()) :: [hit()]
  def hybrid(legs, shape),
    do: rrf(legs, k(), Enum.take(hybrid_weights(shape), length(legs)))

  @doc """
  `rrf/2` with a weight per leg: a hit at rank r of a leg weighted w adds
  `w / (k + rank)`. Ties break as in `rrf/2`.
  """
  @spec rrf([[hit()]], pos_integer(), [number()]) :: [hit()]
  def rrf(legs, k, weights)
      when is_list(legs) and is_integer(k) and k > 0 and length(weights) == length(legs) do
    legs
    |> Enum.zip(weights)
    |> Enum.flat_map(fn {leg, w} -> leg |> Enum.with_index() |> Enum.map(&{&1, w}) end)
    |> Enum.reduce(%{}, fn {{hit, rank}, w}, acc ->
      rrf = w / (k + rank)

      Map.update(acc, hit.id, {hit, rrf, rank}, fn {first, fused, best} ->
        {first, fused + rrf, min(best, rank)}
      end)
    end)
    |> Map.values()
    |> Enum.sort_by(fn {hit, fused, best} -> {-fused, best, hit.id} end)
    |> Enum.map(fn {hit, fused, _best} -> %{hit | score: fused} end)
  end
end
