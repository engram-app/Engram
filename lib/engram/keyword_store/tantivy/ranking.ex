defmodule Engram.KeywordStore.Tantivy.Ranking do
  @moduledoc """
  Index vnext ranking knobs the app owns, so retuning needs no kwsearch
  deploy. Word pairs (`kwfeed` v2): a search sends the query's adjacent
  word-pair term ids, quoted-phrase pairs at `w_quoted` and the rest at
  `w_adjacent`. A pair is a boost on top of the body terms, never a term of
  its own weight; `Engram.Search.PhraseCheck` stays the exact verifier.

  Pairs exist only in generation 2 and up (`v2?/1`, kwfeed `V2_FROM_GEN`):
  a gen 1 index has no pair field and gets neither v2 columns nor pair
  fields in a request, so old and new indexes never mix. The sparse store
  never sees pairs (#2281).

  Weights are ServiceConfig overrides in percent: `kwsearch_w_quoted_pct`
  (default #{200}) and `kwsearch_w_adjacent_pct` (default #{30}); 0 turns
  that kind off. kwsearch refuses a weight above 4.0.
  """

  alias Engram.ServiceConfig

  # kwfeed `V2_FROM_GEN`: the first generation whose rows and requests are v2.
  @v2_from_gen 2
  @w_quoted_pct 200
  @w_adjacent_pct 30

  @doc "Whether generation `gen` reads and writes kwfeed v2 (word pairs)."
  @spec v2?(integer()) :: boolean()
  def v2?(gen), do: gen >= @v2_from_gen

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
    if v2?(gen) do
      %{quoted: wq, adjacent: wa} = weights()

      %{}
      |> put_pairs(:pairs_quoted, :w_quoted, quoted, wq)
      |> put_pairs(:pairs_adjacent, :w_adjacent, adjacent, wa)
    else
      %{}
    end
  end

  defp put_pairs(body, _key, _wkey, [], _w), do: body
  defp put_pairs(body, _key, _wkey, _pairs, w) when w == 0, do: body
  defp put_pairs(body, key, wkey, pairs, w), do: body |> Map.put(key, pairs) |> Map.put(wkey, w)

  @doc """
  The gen 1 (v1) column inside a v2 one: its body section, byte-identical
  to the v1 column (kwfeed `v1_of`; a sub-binary, no copy). For a dual-gen
  write from one v2 encode. Only ever given a v2 column: a v1 column's
  first byte is a term id's, so the two are told apart by the caller's
  generation, never by sniffing.
  """
  @spec v1_of(binary()) :: binary()
  def v1_of(v2_column)

  def v1_of(<<2, _flags, n::little-32, body::binary-size(n * 8), _::binary>>), do: body

  @doc "A v2 doc with no terms at all (kwfeed `pack_v2(false, [], [], [])`)."
  @spec empty_v2() :: binary()
  def empty_v2, do: <<2, 0, 0::little-32, 0::little-32, 0::little-32>>
end
