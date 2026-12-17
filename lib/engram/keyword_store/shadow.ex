defmodule Engram.KeywordStore.Shadow do
  @moduledoc """
  Shadow compare (search storage roadmap P2 task 8): on a sample of live
  searches, the kwsearch keyword leg runs beside the sparse store's and the
  two top 10s are compared. Metrics only: the result is never served, and
  the search does not wait for it (a supervised task after the reply path).

  Runs only while reads stay on the sparse store (`KeywordStore.read/0`),
  the feed is written, and `:keyword_shadow_permille` (`KEYWORD_SHADOW_RATE`
  at boot, a runtime override after; default 0: off) picks the search. Each
  sample costs one extra keyword-only query on each store: at most
  ONE runs at a time (else the sample is dropped), and the sparse one takes
  a slot of the live searches' gate only when one is free right now with
  another to spare, under its own key (`Engram.Search.Gate.try_run/1`): it
  never waits, never queues, never uses a user's per-user slots, and is
  dropped (outcome `busy`) instead (reviews M2, N1).

  Emits `[:engram, :search, :keyword_shadow]` with `overlap` (share of the
  sparse top 10 that kwsearch also returned, 1.0 when both are empty; also
  as a whole percent, `overlap_pct`, for `Engram.PromEx.Search`),
  `tantivy_ms` and `sparse_ms`, tagged `outcome`: `ok`, `busy` (the sparse
  leg was refused by the gate), `skipped` while the kwsearch circuit
  breaker is open (`Tantivy.Breaker`: no kwsearch call, no sparse leg), or
  `error` when either leg failed (kwsearch down or rebuilding counts here,
  not in the live fallback counter).
  """

  alias Engram.BoundedTask
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Tantivy
  alias Engram.Search.Gate
  alias Engram.ServiceConfig

  @top 10
  @max_in_flight 1

  @doc "Starts a compare for this search when sampled; never blocks or fails it."
  @spec maybe_compare(map(), keyword()) :: :ok
  def maybe_compare(sparse, search_opts) do
    permille = ServiceConfig.get(:keyword_shadow_permille, 0)

    if permille > 0 and KeywordStore.read() == :sparse and KeywordStore.feed?() and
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
      {_us, {:error, :breaker_open}} -> emit(:skipped, 0.0, 0, 0)
      {t_us, tantivy} -> compare_sparse(sparse, opts, tantivy, t_us)
    end
  end

  defp compare_sparse(sparse, opts, tantivy, t_us) do
    {s_us, sparse_hits} =
      :timer.tc(fn ->
        Gate.try_run(fn ->
          Gate.pool_busy(:qdrant, fn -> KeywordStore.impl().search(sparse, opts) end)
        end)
      end)

    {outcome, overlap} =
      case {tantivy, sparse_hits} do
        {{:ok, t}, {:ok, q}} -> {:ok, overlap(ids(t), ids(q))}
        {_, {:error, :search_busy}} -> {:busy, 0.0}
        _ -> {:error, 0.0}
      end

    emit(outcome, overlap, t_us, s_us)
  end

  defp emit(outcome, overlap, t_us, s_us) do
    :telemetry.execute(
      [:engram, :search, :keyword_shadow],
      %{
        overlap: overlap,
        overlap_pct: round(overlap * 100),
        tantivy_ms: t_us / 1000,
        sparse_ms: s_us / 1000
      },
      %{outcome: outcome}
    )
  end

  @doc false
  def overlap(tantivy, sparse) do
    case MapSet.size(sparse) do
      0 -> if MapSet.size(tantivy) == 0, do: 1.0, else: 0.0
      n -> MapSet.size(MapSet.intersection(tantivy, sparse)) / n
    end
  end

  defp ids(hits), do: hits |> Enum.take(@top) |> MapSet.new(&to_string(&1.qdrant_id))
end
