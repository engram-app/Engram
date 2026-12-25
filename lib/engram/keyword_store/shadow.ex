defmodule Engram.KeywordStore.Shadow do
  @moduledoc """
  Shadow compare (search storage roadmap P2 task 8): on a sample of live
  searches, the kwsearch keyword leg runs beside the sparse store's and the
  two top 10s are compared. Metrics only: the result is never served, and
  the search does not wait for it (a supervised task after the reply path).

  Runs while both stores are written: the feed (`KeywordStore.feed?/0`)
  and the sparse store (`KeywordStore.sparse_written?/0`), and
  `:keyword_shadow_permille` (`KEYWORD_SHADOW_RATE` at boot, a runtime
  override after; default 0: off) picks the search. Which store serves
  (`KeywordStore.read/0`) does not matter: the compare runs the same two
  legs either way, so its metrics carry on after reads move to kwsearch,
  through the window before sparse writes stop. Once kwsearch serves, the
  user saw its list, so `Shadow.Opens` favours it (presentation bias): read
  it then as a regression check (opens the sparse leg ranked higher), not
  as "is Tantivy better". Each
  sample costs one extra keyword-only query on each store: at most
  ONE runs at a time (else the sample is dropped), and the sparse one takes
  a slot of the live searches' gate only when one is free right now with
  another to spare, under its own key (`Engram.Search.Gate.try_qdrant/1`): it
  never waits, never queues, never uses a user's per-user slots, and is
  dropped (outcome `busy`) instead (reviews M2, N1).

  Emits `[:engram, :search, :keyword_shadow]` with `overlap` (share of the
  sparse top 10 that kwsearch also returned, 1.0 when both are empty; also
  as a whole percent, `overlap_pct`, for `Engram.PromEx.Search`), the
  shared ids over the longer of the two top 3s and top 5s
  (`overlap_top3_pct`, `overlap_top5_pct`), the `jaccard_pct` (shared over
  the union of the two top 10s; these three are symmetric), `tantivy_ms`
  and `sparse_ms`, tagged `outcome`: `ok`, `busy` (the sparse leg was
  refused by the gate), `skipped` while the kwsearch circuit breaker is open (`Tantivy.Breaker`: no kwsearch
  call, no sparse leg), or `error` when either leg failed (kwsearch down or
  rebuilding counts here, not in the live fallback counter); and `top1`,
  `same` or `different` first hit (`none` unless ok). All on point (chunk)
  ids.

  An ok compare then folds both lists to ranked note ids (one Postgres
  read, in this task) for `Shadow.Opens`, which ranks the note the user
  opens next in each leg: the "is Tantivy better" signal. How to read both:
  `docs/context/keyword-shadow-quality.md`.
  """

  alias Engram.Accounts.User
  alias Engram.BoundedTask
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Shadow.Opens
  alias Engram.KeywordStore.Tantivy
  alias Engram.Notes
  alias Engram.Search.Gate
  alias Engram.ServiceConfig

  @top 10
  @max_in_flight 1

  # What a compare that did not get both lists reports.
  @no_quality %{
    overlap: 0.0,
    overlap_pct: 0,
    overlap_top3_pct: 0,
    overlap_top5_pct: 0,
    jaccard_pct: 0,
    top1: :none
  }

  @doc "Starts a compare for this search when sampled; never blocks or fails it."
  @spec maybe_compare(map(), keyword()) :: :ok
  def maybe_compare(sparse, search_opts) do
    permille = ServiceConfig.get(:keyword_shadow_permille, 0)

    if permille > 0 and KeywordStore.feed?() and KeywordStore.sparse_written?() and
         :rand.uniform(1000) <= permille,
       do: start(sparse, search_opts),
       else: :ok
  end

  # A slot, then a supervised task that gives it back (`Engram.BoundedTask`).
  # No slot, or no task: the sample is dropped, never a raise inside the
  # live search.
  defp start(sparse, search_opts) do
    _ = BoundedTask.start(__MODULE__, @max_in_flight, fn -> compare(sparse, search_opts) end)
    :ok
  end

  @doc "Runs both keyword legs for one search and emits the compare."
  @spec compare(map(), keyword()) :: :ok
  def compare(sparse, search_opts) do
    opts = Keyword.put(search_opts, :limit, @top)

    case :timer.tc(fn -> Tantivy.keyword_hits(sparse, opts) end) do
      {_us, {:error, :breaker_open}} -> emit(:skipped, @no_quality, 0, 0)
      {t_us, tantivy} -> compare_sparse(sparse, opts, tantivy, t_us)
    end
  end

  defp compare_sparse(sparse, opts, tantivy, t_us) do
    {s_us, sparse_hits} =
      :timer.tc(fn ->
        Gate.try_qdrant(fn -> KeywordStore.impl().search(sparse, opts) end)
      end)

    case {tantivy, sparse_hits} do
      {{:ok, t}, {:ok, s}} ->
        {t, s} = {Enum.take(t, @top), Enum.take(s, @top)}
        :ok = emit(:ok, quality(point_ids(t), point_ids(s)), t_us, s_us)
        remember(Keyword.fetch!(opts, :user_id), t, s, :keyword)

      {_, {:error, :search_busy}} ->
        emit(:busy, @no_quality, t_us, s_us)

      _ ->
        emit(:error, @no_quality, t_us, s_us)
    end
  end

  @doc """
  Keeps the two ranked hit lists of a `kind` of compare as note ids, for the
  user's next open (`Opens`). One read of the points' notes.
  """
  @spec remember(term(), [map()], [map()], Opens.kind()) :: :ok
  def remember(user_id, first, second, kind) do
    points = Enum.uniq(point_ids(first) ++ point_ids(second))
    notes = Notes.note_ids_by_qdrant_points(%User{id: to_string(user_id)}, points)
    Opens.record(user_id, note_ranks(first, notes), note_ranks(second, notes), kind: kind)
  end

  defp emit(outcome, quality, t_us, s_us) do
    measurements =
      quality
      |> Map.delete(:top1)
      |> Map.merge(%{tantivy_ms: t_us / 1000, sparse_ms: s_us / 1000})

    :telemetry.execute(
      [:engram, :search, :keyword_shadow],
      measurements,
      %{outcome: outcome, top1: quality.top1}
    )
  end

  @doc """
  How two ranked id lists (kwsearch's, then the sparse store's) agree:
  `overlap` (and `overlap_pct`) over the whole lists, `overlap_top3_pct`
  and `overlap_top5_pct` (shared over the longer of the two first 3s and
  5s), the `jaccard_pct` (these three are symmetric), and `top1` (`:same`
  or `:different`). Two empty lists agree fully.
  """
  @spec quality([String.t()], [String.t()]) :: map()
  def quality(tantivy, sparse) do
    {t, s} = {MapSet.new(tantivy), MapSet.new(sparse)}
    overlap = overlap(t, s)

    %{
      overlap: overlap,
      overlap_pct: pct(overlap),
      overlap_top3_pct: pct(top_overlap(tantivy, sparse, 3)),
      overlap_top5_pct: pct(top_overlap(tantivy, sparse, 5)),
      jaccard_pct: pct(jaccard(t, s)),
      top1: if(List.first(tantivy) == List.first(sparse), do: :same, else: :different)
    }
  end

  @doc false
  def overlap(tantivy, sparse) do
    case MapSet.size(sparse) do
      0 -> if MapSet.size(tantivy) == 0, do: 1.0, else: 0.0
      n -> MapSet.size(MapSet.intersection(tantivy, sparse)) / n
    end
  end

  # Shared over the longer of the two top k, so it reads the same whichever
  # leg came back short (kwsearch {a, b, c} vs sparse {a} is 1 of 3, not 100).
  # Both full, that is shared / k; both empty, full agreement.
  defp top_overlap(tantivy, sparse, k) do
    {t, s} = {MapSet.new(Enum.take(tantivy, k)), MapSet.new(Enum.take(sparse, k))}
    shared_over(t, s, max(MapSet.size(t), MapSet.size(s)))
  end

  defp jaccard(tantivy, sparse),
    do: shared_over(tantivy, sparse, MapSet.size(MapSet.union(tantivy, sparse)))

  # Shared ids over `n`; nothing on either side (n = 0) is full agreement.
  defp shared_over(_t, _s, 0), do: 1.0
  defp shared_over(t, s, n), do: MapSet.size(MapSet.intersection(t, s)) / n

  defp pct(share), do: round(share * 100)

  @doc """
  Hits folded to their notes in rank order: a note's first chunk ranks it,
  its later chunks are dropped, and so are points with no note in `notes`
  (`%{point_id => note_id}`).
  """
  @spec note_ranks([map()], %{String.t() => String.t()}) :: [String.t()]
  def note_ranks(hits, notes) do
    hits
    |> Enum.flat_map(&List.wrap(notes[to_string(&1.qdrant_id)]))
    |> Enum.uniq()
  end

  @doc "The hits' point ids, in rank order."
  @spec point_ids([map()]) :: [String.t()]
  def point_ids(hits), do: hits |> Enum.map(&to_string(&1.qdrant_id)) |> Enum.uniq()
end
