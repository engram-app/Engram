defmodule Engram.KeywordStore.Tantivy.Ranking do
  @moduledoc """
  Index vnext ranking knobs the app owns, so retuning needs no kwsearch
  deploy. Word pairs (`kwfeed` v2): a search sends the query's adjacent
  word-pair term ids, quoted-phrase pairs at `w_quoted` and the rest at
  `w_adjacent`. A pair is a boost on top of the body terms, never a term of
  its own weight; `Engram.Search.PhraseCheck` stays the exact verifier.

  Pairs exist only in generation 2 and up (`Gens.v2?/1`, kwfeed `V2_FROM_GEN`):
  a gen 1 index has no pair field and gets neither v2 columns nor pair
  fields in a request, so old and new indexes never mix. The sparse store
  never sees pairs (#2281).

  Weights are ServiceConfig overrides in percent: `kwsearch_w_quoted_pct`
  (default #{200}) and `kwsearch_w_adjacent_pct` (default #{30}); 0 turns
  that kind off. kwsearch refuses a weight above 4.0.

  Body and heading knobs (`field_params/1`, kwsearch's `shard::Rank`, same
  ranges as the overrides):

    * `kwsearch_heading_weight_pct` (default #{50}, gen 2 on): weight of the
      heading field's BM25 score (headings below the title), percent of
      the body's. 0 is the v1 ranking.
    * `kwsearch_merged_avg_pct` (default #{130}, gen 2 on): a merged chunk's
      body (`Engram.Indexing.merged_chunk?/1`) normalizes against this
      percent of the user's average chunk length, a lighter length penalty.
      100 is the v1 ranking; 130 matches b 0.25 at 1.5 x average length.
    * `kwsearch_body_avg_pct` (default #{100}, today's ranking, every
      generation): the same stretch for unmerged chunks (the multilingual
      eval). A stretch keeps BM25's intercept, so it is not exactly a lower
      b. Not sent while neutral: a kwsearch binary from before the knobs
      refuses unknown fields, so gen 1 requests stay byte for byte as they
      were until it moves.
  """

  alias Engram.KeywordStore.Tantivy.Gens
  alias Engram.ServiceConfig

  @w_quoted_pct 200
  @w_adjacent_pct 30
  @heading_weight_pct 50
  @merged_avg_pct 130
  @body_avg_pct 100

  @doc "The pair weights, as kwsearch takes them."
  @spec weights() :: %{quoted: float(), adjacent: float()}
  def weights do
    %{
      quoted: ServiceConfig.get(:kwsearch_w_quoted_pct, @w_quoted_pct) / 100,
      adjacent: ServiceConfig.get(:kwsearch_w_adjacent_pct, @w_adjacent_pct) / 100
    }
  end

  @doc """
  The pair fields of a search body for generation `gen`: none below v2,
  for a query with no pairs, or for a kind weighted 0 (no clause to send).
  """
  @spec pair_fields(
          %{quoted: [non_neg_integer()], adjacent: [non_neg_integer()]} | nil,
          integer()
        ) ::
          map()
  def pair_fields(nil, _gen), do: %{}

  def pair_fields(%{quoted: quoted, adjacent: adjacent}, gen) do
    if Gens.v2?(gen) do
      %{quoted: wq, adjacent: wa} = weights()

      %{}
      |> put_pairs(:pairs_quoted, :w_quoted, quoted, wq)
      |> put_pairs(:pairs_adjacent, :w_adjacent, adjacent, wa)
    else
      %{}
    end
  end

  @doc "The body and heading knobs of a search body for generation `gen`."
  @spec field_params(integer()) :: %{optional(atom()) => float()}
  def field_params(gen) do
    knobs =
      if Gens.v2?(gen) do
        [
          w_heading: ServiceConfig.get(:kwsearch_heading_weight_pct, @heading_weight_pct) / 100,
          m: ServiceConfig.get(:kwsearch_merged_avg_pct, @merged_avg_pct) / 100
        ]
      else
        []
      end

    Map.new(knobs ++ body_params())
  end

  # The body knob as a keyword list: empty at the default 100 (today's ranking).
  defp body_params do
    case ServiceConfig.get(:kwsearch_body_avg_pct, @body_avg_pct) do
      100 -> []
      pct -> [m_body: pct / 100]
    end
  end

  defp put_pairs(body, _key, _wkey, [], _w), do: body
  defp put_pairs(body, _key, _wkey, _pairs, w) when w == 0, do: body
  defp put_pairs(body, key, wkey, pairs, w), do: body |> Map.put(key, pairs) |> Map.put(wkey, w)

  @doc """
  The gen 1 (v1) column inside a v2 one: its body section, byte-identical
  to the v1 column (kwfeed `v1_of`, through the NIF so the codec has one
  owner; a sub-binary, no copy). For a dual-gen write from one v2 encode.
  Only ever given a v2 column: the two are told apart by the caller's
  generation, never by sniffing.
  """
  @spec v1_of(binary()) :: binary()
  def v1_of(v2_column), do: Engram.Native.kwfeed_v1_of(v2_column)

  @doc "A v2 doc with no terms at all (kwfeed `pack_v2(false, [], [], [])`)."
  @spec empty_v2() :: binary()
  def empty_v2, do: Engram.Native.kwfeed_empty_v2()
end
