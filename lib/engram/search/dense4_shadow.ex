defmodule Engram.Search.Dense4Shadow do
  @moduledoc """
  What searching the 4-bit vector (`dense4_512`) instead of the 16-bit one
  (`dense`) would change, measured on live searches before `dense4_read` goes
  on. How to read the numbers: `docs/context/qdrant-4bit-vectors.md`.

  `dense4_shadow` (default 0: off) is the share of searches sampled, 0 to 1.
  A sampled search leaves its query vector here (`sample/3`), and once it has
  its answer (`after_search/1`) a supervised task runs its meaning half again:
  on `dense` as today, on `dense4_512` as `dense4_read` would, and an exact
  search on `dense`, the reference. All three carry the live search's filter
  and limit (at least 10). A hybrid search's keyword half is read once and
  fused with each of the three, as the live search fuses them.

  Never an embedding: the vector is the one the search paid for. Not sampled:
  a search without one (keyword-only), and one whose filter Postgres applies
  after Qdrant, because its candidates are not what the user sees.

  It gives way to live searches: one compare at a time per node (else the
  sample is dropped), each request only on a free search slot with another to
  spare (`Gate.try_qdrant/1`), and at most 3 seconds long. Nothing runs
  unless the collection has both vectors and the fill is verified
  (`DenseVectors.comparable?/1`).

  Emits aggregates only, never a query, id, path or vector:

    * `[:engram, :search, :dense4_shadow]`: one per compare, by `outcome`
      (`ok`, `empty`, `busy`, `error`).
    * `..._agreement`: the top 5 and top 10 against the reference's, and
      whether the first hit is the `same`, by `vector` (`dense`, `dense4`) and
      `stage` (`meaning`, `fused`).
    * `..._similarity`: the mean exact similarity of the top 10 over the
      reference's, in ten-thousandths (Peep keeps whole numbers).
    * `..._duration`: each vector search, `exact` included.

  Each carries `size`, the account's points in three steps.
  """

  alias Engram.BoundedTask
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Shadow
  alias Engram.Logger.Metadata
  alias Engram.Search
  alias Engram.Search.Gate
  alias Engram.Search.VectorOutage
  alias Engram.ServiceConfig
  alias Engram.Vector.DenseVectors
  alias Engram.Vector.Qdrant
  alias Engram.Vector.QdrantLayout

  require Logger

  @event [:engram, :search, :dense4_shadow]
  @agreement [:engram, :search, :dense4_shadow_agreement]
  @similarity [:engram, :search, :dense4_shadow_similarity]
  @duration [:engram, :search, :dense4_shadow_duration]

  @sample {__MODULE__, :sample}
  @top 10
  @max_in_flight 1
  @timeout_ms 3_000

  @doc """
  Leaves a search's query vector (and its keyword query, nil without one) for
  `after_search/1`, when sampled. In the process dictionary: the search runs
  in one process, and its answer has no room for it.
  """
  @spec sample([number()] | binary(), map() | nil, keyword()) :: :ok
  def sample(vector, sparse, search_opts) do
    share = ServiceConfig.get(:dense4_shadow, 0)

    _ =
      if share > 0 and search_opts[:post_filter] == nil and :rand.uniform() < share,
        do: Process.put(@sample, {vector, sparse, search_opts})

    :ok
  end

  @doc "Runs `search`, then starts the compare of what it sampled. Returns its result as it is."
  @spec after_search((-> result)) :: result when result: var
  def after_search(search) do
    result = search.()

    _ =
      with {:ok, _hits} <- result,
           {vector, sparse, opts} <- Process.get(@sample),
           false <- VectorOutage.marked?(opts) do
        BoundedTask.start(__MODULE__, @max_in_flight, fn -> compare(vector, sparse, opts) end)
      end

    result
  after
    Process.delete(@sample)
  end

  @doc "Runs and emits one compare."
  @spec compare([number()] | binary(), map() | nil, keyword()) :: :ok
  def compare(vector, sparse, search_opts) do
    if DenseVectors.comparable?(Qdrant.collection_name()) do
      size = size(Keyword.fetch!(search_opts, :user_id))

      opts =
        Keyword.merge(search_opts,
          limit: max(Keyword.get(search_opts, :limit, @top), @top),
          with_vector: false,
          timeout_ms: @timeout_ms,
          op: :shadow_search
        )

      emit(run(vector, sparse, opts, size), size)
    else
      :ok
    end
  catch
    kind, reason ->
      Logger.warning(
        "4-bit shadow compare failed",
        Metadata.with_category(:warning, :search,
          reason_label: :dense4_shadow_failed,
          reason: Metadata.safe_reason(if(kind == :error, do: reason, else: kind))
        )
      )

      emit(:error, :unknown)
  end

  defp emit(outcome, size),
    do: :telemetry.execute(@event, %{count: 1}, %{outcome: outcome, size: size})

  defp run(vector, sparse, opts, size) do
    with {:ok, dense} <- timed(:dense, size, vector, opts, using: QdrantLayout.float16()),
         {:ok, dense4} <- timed(:dense4, size, vector, opts, using: QdrantLayout.turbo4()),
         {:ok, [_ | _] = exact} <-
           timed(:exact, size, vector, opts, using: QdrantLayout.float16(), exact: true),
         {:ok, scores} <- scores(vector, opts, exact, top(dense) ++ top(dense4)) do
      meaning = %{dense: dense, dense4: dense4, exact: exact}
      fused = fused(sparse, meaning, opts)

      :ok = agreement(:meaning, meaning, size)
      :ok = similarity(meaning, scores, size)
      :ok = if fused, do: agreement(:fused, fused, size), else: :ok

      # The nearest to what the user saw, for the note they open next.
      seen = fused || meaning
      :ok = Shadow.remember(opts[:user_id], top(seen.dense4), top(seen.dense), :dense4)
    else
      {:ok, []} -> :empty
      {:error, :search_busy} -> :busy
      {:error, _reason} -> :error
    end
  end

  defp timed(name, size, vector, opts, how) do
    {us, result} = :timer.tc(fn -> search(vector, Keyword.merge(opts, how)) end)

    if match?({:ok, _}, result),
      do: :telemetry.execute(@duration, %{ms: us / 1000}, %{vector: name, size: size})

    result
  end

  defp search(vector, opts),
    do: Gate.try_qdrant(fn -> Qdrant.search(Qdrant.collection_name(), vector, opts) end)

  # The exact similarity of every point ranked: the exact search's own, and
  # one more exact search over just the points it did not return.
  defp scores(vector, opts, exact, ranked) do
    known = by_id(exact)

    case Enum.reject(Shadow.point_ids(ranked), &is_map_key(known, &1)) do
      [] ->
        {:ok, known}

      missing ->
        only = [
          using: QdrantLayout.float16(),
          exact: true,
          point_ids: missing,
          limit: length(missing)
        ]

        with {:ok, hits} <- search(vector, Keyword.merge(opts, only)),
             do: {:ok, Map.merge(known, by_id(hits))}
    end
  end

  defp by_id(hits), do: Map.new(hits, &{to_string(&1.qdrant_id), &1.score})

  # Each meaning list fused with the one keyword list; nil when there is none.
  defp fused(nil, _meaning, _opts), do: nil

  defp fused(sparse, meaning, opts) do
    case Gate.try_qdrant(fn -> KeywordStore.keyword_leg(sparse, opts) end) do
      {:ok, keyword} ->
        Map.new(meaning, fn {name, hits} ->
          {:ok, page} = Qdrant.fuse(nil, [hits, keyword], opts[:limit], opts)
          {name, page}
        end)

      {:error, _reason} ->
        nil
    end
  end

  defp agreement(stage, lists, size) do
    exact = Shadow.point_ids(top(lists.exact))

    for name <- [:dense, :dense4] do
      quality = Shadow.quality(Shadow.point_ids(top(lists[name])), exact)

      :telemetry.execute(
        @agreement,
        %{top5_pct: quality.overlap_top5_pct, top10_pct: quality.overlap_pct},
        %{vector: name, stage: stage, top1: quality.top1, size: size}
      )
    end

    :ok
  end

  # No ratio when either mean is missing or the reference's is not positive.
  defp similarity(lists, scores, size) do
    exact = mean(lists.exact, scores)

    for name <- [:dense, :dense4],
        got = mean(lists[name], scores),
        exact != nil and exact > 0 do
      :telemetry.execute(
        @similarity,
        %{per_10k: round(10_000 * got / exact)},
        %{vector: name, size: size}
      )
    end

    :ok
  end

  # A point deleted between two of the searches has no exact similarity.
  defp mean(hits, scores) do
    case for id <- Shadow.point_ids(top(hits)), score = scores[id], do: score do
      [] -> nil
      found -> Enum.sum(found) / length(found)
    end
  end

  defp top(hits), do: Enum.take(hits, @top)

  # The steps are about where Qdrant stops comparing every vector and walks
  # the graph: 5,000 points for the 16-bit vector, 39,000 for the 4-bit one
  # (per segment, so a rough guide). 0 is a count that failed.
  defp size(user_id) do
    case Search.tenant_points(%{id: user_id}) do
      0 -> :unknown
      n when n < 5_000 -> :under_5k
      n when n < 39_000 -> :under_39k
      _ -> :over_39k
    end
  end
end
