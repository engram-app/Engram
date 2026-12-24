defmodule Engram.Search.PhraseCheck do
  @moduledoc """
  Quoted phrases, checked at query time. The keyword vector holds single
  words only (keyword v5 dropped the adjacent-pair dims, 50 to 70% of the
  sparse entries), so word order is verified here instead, on the text the
  search path already loaded and decrypted.

  The top 100 fused hits are checked, and up to 50 of the next hundred when
  those cannot fill the page (`check/5`), with the indexer's own tokenizer
  (`Engram.Native.phrase_matches_nif/4`: same normalisation, stemming and CJK
  bigrams, not a substring test). Hits that hold more of the
  quoted phrases move above the rest; the order inside each group is kept and
  nothing is dropped. A hit with no text is simply unverified.

  The reranker, MMR and the page cut all read `:score`, so a verified hit's
  score is lifted by the head's score range times the phrases it holds: it
  then sorts above every unverified hit, and above a hit with fewer phrases.
  """

  # Fused ids fetched for a quoted query, how many are loaded and checked
  # first, how many more after that, and the text read from each. Past 100
  # because with the doubled chunk sizes the right chunk ranks lower. 50 more
  # and not the whole second hundred: about as good for half the extra loads
  # (quoted nDCG@10 on doubled chunks against the smaller ones: 0.980 at 100,
  # 0.998 at 100 + 50, 1.000 at 200). A floor point holds a whole note (up to
  # 1 MiB), so a phrase past `@max_text_bytes` of one stays unverified rather
  # than costing a megabyte of tokenizing per hit.
  @candidates 200
  @first 100
  @more 50
  @max_text_bytes 65_536

  @doc "How many fused ids a quoted query fetches."
  # No @spec: the body is a literal, so dialyzer rejects any wider contract.
  def candidates, do: @candidates

  @doc """
  Loads `ranked` (hits without text) with `load`, and promotes the hits that
  hold `phrases`. Loading is what a check costs: each hit's note is read,
  decrypted and chunked again. So the first #{@first} hits are loaded (or
  `pool`, the hits the page is cut from, when that is more), and more only
  when `full?` says that the hits of the first load which hold every phrase
  do not fill the page: the next #{@more} the keyword leg returned. A hit
  marked `:dense_only` (`Engram.Vector.Qdrant.fuse/4`) is skipped there: the
  keyword leg did not return it, so it hardly ever holds the phrase's words.

  When the first load leaves fewer than `pool` hits (trashed notes, notes
  out of scope), all the rest is loaded, so the page is not cut short.

  `load` answers `{:ok, {hits_with_text, rows}}`, and `check/5` the same with
  the rows of both loads. A failed second load leaves the first one's result.
  """
  @spec check(
          [map()],
          {[String.t()], atom() | nil},
          pos_integer(),
          ([map()] -> {:ok, {[map()], map()}} | {:error, term()}),
          ([map()], map() -> boolean())
        ) :: {:ok, {[map()], map()}} | {:error, term()}
  def check(ranked, {phrases, language}, pool, load, full?) do
    {first, rest} = Enum.split(ranked, max(@first, pool))
    load = fn hits -> hits |> Enum.map(&Map.delete(&1, :dense_only)) |> load.() end

    with {:ok, {hits, rows}} <- load.(first) do
      counts = hits |> Enum.take(@candidates) |> counts(phrases, language)
      exact = for {hit, n} <- Enum.zip(hits, counts), n == length(phrases), do: hit
      rest = if length(hits) < pool, do: rest, else: next_keyword_hits(rest)

      with true <- rest != [] and not full?.(exact, rows),
           {:ok, {more, more_rows}} <- load.(rest) do
        {:ok, {promote(hits ++ more, phrases, language, counts), Map.merge(rows, more_rows)}}
      else
        _ -> {:ok, {promote(hits, phrases, language, counts), rows}}
      end
    end
  end

  defp next_keyword_hits(rest),
    do: rest |> Enum.reject(&is_map_key(&1, :dense_only)) |> Enum.take(@more)

  @doc """
  `candidates`, the ones holding more of `phrases` first. `counted`: the
  phrase counts of the leading candidates, when already known.
  """
  @spec promote([map()], [String.t()], atom() | nil, [non_neg_integer()]) :: [map()]
  def promote(candidates, phrases, language, counted \\ [])
  def promote(candidates, [], _language, _counted), do: candidates
  def promote([], _phrases, _language, _counted), do: []

  def promote(candidates, phrases, language, counted) do
    {head, tail} = Enum.split(candidates, @candidates)
    counts = counted ++ (head |> Enum.drop(length(counted)) |> counts(phrases, language))

    scores = for c <- head, is_number(c[:score]), do: c.score
    bonus = if scores == [], do: 0.0, else: Enum.max(scores) - Enum.min(scores) + 1.0e-9

    promoted =
      head
      |> Enum.zip(counts)
      |> Enum.with_index()
      |> Enum.sort_by(fn {{_c, n}, _i} -> -n end)
      |> Enum.with_index()
      |> Enum.map(fn {{{c, n}, from}, to} -> {lift(c, n, bonus), n > 0 and to < from} end)

    :telemetry.execute(
      [:engram, :search, :phrase_check],
      %{checked: length(head), promoted: Enum.count(promoted, &elem(&1, 1))},
      %{}
    )

    Enum.map(promoted, &elem(&1, 0)) ++ tail
  end

  # How many of the phrases each hit holds.
  defp counts([], _phrases, _language), do: []

  defp counts(hits, phrases, language) do
    Engram.Native.phrase_matches_nif(
      Enum.map(hits, &(Map.get(&1, :text) || "")),
      phrases,
      Engram.KeywordIndex.Tokenizer.lang(language),
      @max_text_bytes
    )
  end

  defp lift(%{score: score} = c, n, bonus) when n > 0 and is_number(score),
    do: %{c | score: score + n * bonus}

  defp lift(c, _n, _bonus), do: c
end
