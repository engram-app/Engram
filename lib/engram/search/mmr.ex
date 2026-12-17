defmodule Engram.Search.MMR do
  @moduledoc """
  Maximal Marginal Relevance reselection.

  Greedily picks `limit` candidates from a relevance-sorted pool, each step
  maximising `(1 - d) * rel - d * max_sim_to_already_picked`, where `rel` is the
  candidate's relevance score normalised to [0,1] within the pool and `sim` is
  cosine similarity between dense vectors. `d` (diversity) ∈ [0,1].

  `d == 0.0` short-circuits to the relevance order (no vectors required).

  The selection runs in Rust (`Engram.Native.mmr_select/5`, #1798): O(pool ×
  limit) dot products over unit vectors, each candidate carrying its running
  max similarity to the picked set (#1617). In Elixir every multiply-add
  allocated a boxed float, ~2.5 s for a limit-50 rerank over a 200 × 1024
  pool. Ties resolve in pool order.

  A nil or zero vector (a sparse-only chunk: frontmatter, data, canvas) is
  similarity 1.0 to every chunk of its own note (`{vault_id, source_path}`)
  and otherwise takes the direction of that note's best dense chunk in the
  pool. Scored 0.0, it dodged every penalty and outranked the note's prose.
  With no dense sibling it has no direction: 0.0.
  """

  @spec rerank([map()], pos_integer(), float()) :: [map()]
  def rerank(candidates, limit, diversity)

  def rerank(candidates, limit, diversity) when diversity == 0.0,
    do: Enum.take(candidates, limit)

  def rerank(_candidates, limit, _diversity) when limit <= 0, do: []

  def rerank(candidates, limit, diversity)
      when is_list(candidates) and is_number(diversity) do
    if Enum.all?(candidates, &no_direction?(Map.get(&1, :vector))),
      do: candidates |> Enum.sort_by(& &1.score, :desc) |> Enum.take(limit),
      else: select(candidates, limit, diversity)
  end

  # A pool with no dense vector at all (a keyword-only page from a store
  # that returned none, or a failed vector retrieve) carries no similarity
  # information: relevance order, sorted here (stable, so ties keep pool
  # order as in the NIF) because a grouped pool (`Search.collapse_to_notes/1`)
  # arrives in path order. Through the NIF the same-note rule below
  # would treat every chunk of a note as identical and collapse the page to
  # one chunk per note. A pool with any dense vector keeps that rule, so a
  # note of only sparse chunks cannot flood a mixed page.
  defp select(candidates, limit, diversity) do
    pool = List.to_tuple(candidates)

    candidates
    |> Enum.map(&Map.get(&1, :vector))
    |> Engram.Native.mmr_select(
      Enum.map(candidates, & &1.score),
      note_groups(candidates),
      limit,
      diversity
    )
    |> Enum.map(&elem(pool, &1))
  end

  # nil, or a proper list of numbers that are all zero (no direction in the
  # NIF either). Anything else, including a value the NIF refuses, goes to
  # the NIF, which validates it.
  defp no_direction?(nil), do: true
  defp no_direction?(v) when is_list(v), do: zero_list?(v)
  defp no_direction?(_v), do: false

  defp zero_list?([]), do: true
  defp zero_list?([x | rest]) when is_number(x) and x == 0, do: zero_list?(rest)
  defp zero_list?(_), do: false

  # One integer per note. A candidate without a source_path is its own group.
  defp note_groups(candidates) do
    keys =
      candidates
      |> Enum.with_index()
      |> Enum.map(fn
        {%{source_path: path} = c, _i} when is_binary(path) -> {Map.get(c, :vault_id), path}
        {_c, i} -> {:solo, i}
      end)

    ids = keys |> Enum.uniq() |> Enum.with_index() |> Map.new()
    Enum.map(keys, &Map.fetch!(ids, &1))
  end
end
