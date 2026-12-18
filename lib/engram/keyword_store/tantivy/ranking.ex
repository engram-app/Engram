defmodule Engram.KeywordStore.Tantivy.Ranking do
  @moduledoc """
  The kwsearch ranking knobs, one owner. kwsearch only bounds them (its
  `shard::Rank`, same ranges as the overrides below); the values live here,
  sent with every search of a v2 generation, so the search-quality eval
  retunes them with a service override, without a deploy or a rebuild.

    * `kwsearch_heading_weight_pct` (default #{50}): weight of the heading
      field's BM25 score (headings below the title), percent of the body's.
      0 is the v1 ranking.
    * `kwsearch_merged_avg_pct` (default #{130}): a merged chunk's body
      (`Engram.Indexing.merged_chunk?/1`) normalizes against this percent of the
      user's average chunk length, a lighter length penalty than the
      shipped BM25 b 0.75. 100 is the v1 ranking. 130 matches b 0.25 at a
      typical merged length (1.5 x average); tune it on the eval.

  Generation 1 (v1 format) takes neither: it has no heading or merged field.
  """

  alias Engram.ServiceConfig

  @heading_weight_pct 50
  @merged_avg_pct 130

  @doc "The search body fields of generation `gen`: none for generation 1."
  @spec params(integer()) :: %{optional(:w_heading) => float(), optional(:m) => float()}
  def params(gen) when gen <= 1, do: %{}

  def params(_gen) do
    %{
      w_heading: ServiceConfig.get(:kwsearch_heading_weight_pct, @heading_weight_pct) / 100,
      m: ServiceConfig.get(:kwsearch_merged_avg_pct, @merged_avg_pct) / 100
    }
  end
end
