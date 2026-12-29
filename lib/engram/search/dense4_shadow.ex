defmodule Engram.Search.Dense4Shadow do
  @moduledoc """
  What searching the 4-bit vector (`dense4_512`) instead of the 16-bit one
  (`dense`) would change, measured on live searches before `dense4_read` goes
  on. How to read the numbers: `docs/context/qdrant-4bit-vectors.md`.

  `dense4_shadow` (default 0: off) is the share of searches sampled, 0 to 1.
  A sampled search leaves its query vector here (`sample/3`), and once it has
  its answer (`after_search/1`) a supervised task runs its meaning half again:
  on `dense` as today, and on `dense4_512` as `dense4_read` would, both with
  the live search's filter and limit (at least 10). They are held against a
  `reference`:

    * `exact`: an exact search on `dense`.
    * `union`: the two top 10s together, ordered by exact similarity (one
      lookup of at most 20 points). For accounts of 25,000 points or more,
      where an exact search would hold Qdrant's threads too long, and when it
      fails. It cannot show a hit that both searches miss.

  A hybrid search's keyword half is read once and fused with each list, as the
  live search fuses them.

  Never an embedding: the vector is the one the search paid for. Not sampled:
  a search without one (keyword-only), and one whose filter Postgres applies
  after Qdrant, because its candidates are not what the user sees.

  It gives way to live searches: one compare per user in 10 minutes and one at
  a time, both per node, each request only on a free search slot with another
  to spare (`Gate.try_qdrant/1`), and at most 3 seconds long. Nothing runs
  unless the collection has both vectors and the fill is verified
  (`DenseVectors.comparable?/1`).

  Emits aggregates only, never a query, id, path or vector:

    * `[:engram, :search, :dense4_shadow]`: one per compare, by `outcome`
      (`ok`, `empty`, `busy`: dropped or refused a slot, `error`), `failed`
      (`dense`, `dense4`, `exact`, `scores`, `none`) and `reference`. An `ok`
      one with `failed: :exact` fell back to the union.
    * `..._agreement`: the top 5 and top 10 against the reference's, and
      whether the first hit is the `same`, by `vector` (`dense`, `dense4`) and
      `stage` (`meaning`, `fused`).
    * `..._similarity`: the summed exact similarity of the top 10 over the
      reference's, in ten-thousandths (Peep keeps whole numbers).
    * `..._duration`: each vector search, `exact` included, by `status`.
      `dense4_warm` is the 4-bit search once more, right after the first: its
      data is loaded by then, as `dense`'s is by the live search. A time only:
      nothing else of a compare depends on it.

  Each carries `source` (`live`, or `check` for `check/3`) and `size`, the
  account's points in steps (`size_step/1`), and the middle two `reference`.

  `check/3` is the same compare for `Engram.Workers.CheckDense4`: the query is
  a stored point's own vector, and that point is left out of every list.
  """

  alias Engram.BoundedTask
  alias Engram.Cache
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Shadow
  alias Engram.Logger.Metadata
  alias Engram.Search
  alias Engram.Search.Gate
  alias Engram.Search.SearchProfile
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
           false <- VectorOutage.marked?(opts),
           do: start(vector, sparse, opts)

    result
  after
    Process.delete(@sample)
  end

  # One compare per user in `:dense4_shadow_user`'s 10 minutes, so that no one
  # account is the whole sample. A dropped one does not use up its turn.
  defp start(vector, sparse, opts) do
    user = to_string(Keyword.fetch!(opts, :user_id))

    if Cache.get(:dense4_shadow_user, user) == :miss do
      case BoundedTask.start(__MODULE__, @max_in_flight, fn -> compare(vector, sparse, opts) end) do
        :ok -> Cache.put(:dense4_shadow_user, user, true)
        :busy -> emit(done(:busy), %{size: :unknown, source: :live})
      end
    end
  end

  @doc "Runs and emits one compare of a live search."
  @spec compare([number()] | binary(), map() | nil, keyword()) :: :ok
  def compare(vector, sparse, search_opts) do
    _ = compared(vector, sparse, search_opts, :live)
    :ok
  end

  @doc """
  Runs and emits one compare with a stored point's `vector` as the query, over
  all of the user's vaults, and says how it ended. The point itself is in no
  list. As wide as a user's search: Qdrant rescores a multiple of the limit.
  `:not_comparable`: nothing ran (`DenseVectors.comparable?/1`). It is not
  kept for the note opened next, and does not use the user's 10 minutes.
  """
  @spec check(Ecto.UUID.t(), String.t(), [number()]) ::
          :ok | :empty | :busy | :error | :not_comparable
  def check(user_id, point_id, vector) do
    width = %SearchProfile{}.candidate_pool
    opts = [user_id: user_id, exclude_point_ids: [point_id], limit: width]
    compared(vector, nil, opts, :check)
  end

  defp compared(vector, sparse, search_opts, source) do
    if DenseVectors.comparable?(Qdrant.collection_name()) do
      base = %{size: size(Keyword.fetch!(search_opts, :user_id)), source: source}

      opts =
        Keyword.merge(search_opts,
          limit: max(Keyword.get(search_opts, :limit, @top), @top),
          with_vector: false,
          timeout_ms: @timeout_ms,
          op: :shadow_search
        )

      vector |> run(sparse, opts, base) |> emit(base)
    else
      :not_comparable
    end
  catch
    kind, reason ->
      warn("4-bit shadow compare failed", kind, reason)
      emit(done(:error), %{size: :unknown, source: source})
  end

  defp warn(message, kind, reason) do
    Logger.warning(
      message,
      Metadata.with_category(:warning, :search,
        reason_label: :dense4_shadow_failed,
        reason: Metadata.safe_reason(if(kind == :error, do: reason, else: kind))
      )
    )
  end

  defp done(outcome, failed \\ :none, reference \\ :none),
    do: %{outcome: outcome, failed: failed, reference: reference}

  defp emit(done, base) do
    :telemetry.execute(@event, %{count: 1}, Map.merge(done, base))
    done.outcome
  end

  defp run(vector, sparse, opts, %{source: source} = base) do
    with {:ok, _hits} <- load_dense(vector, opts, base),
         {:ok, dense} <- timed(:dense, base, vector, opts, using: QdrantLayout.float16()),
         {:ok, dense4} <- timed(:dense4, base, vector, opts, using: QdrantLayout.turbo4()),
         :ok = time_warm(vector, opts, base),
         {:ok, exact, failed} <- exact(vector, opts, base),
         {:ok, scores} <- scores(vector, opts, exact || [], top(dense) ++ top(dense4)),
         [_ | _] = best <- exact || ranked(scores) do
      labels = Map.put(base, :reference, if(exact, do: :exact, else: :union))
      meaning = %{dense: dense, dense4: dense4, best: best}
      fused = fused(sparse, meaning, opts)

      :ok = agreement(:meaning, meaning, labels)
      :ok = similarity(meaning, scores, labels)
      :ok = against_union(meaning, scores, labels)
      :ok = if fused, do: agreement(:fused, fused, labels), else: :ok
      :ok = remember(source, opts[:user_id], if(sparse, do: fused, else: meaning))

      done(:ok, failed, labels.reference)
    else
      [] -> done(:empty)
      {:failed, _name, :search_busy} -> done(:busy)
      {:failed, name, _reason} -> done(:error, name)
    end
  end

  # A live search has just read `dense`'s data for this query. A check has no
  # live search, so one goes first, thrown away.
  defp load_dense(_vector, _opts, %{source: :live}), do: {:ok, []}

  defp load_dense(vector, opts, %{source: :check}),
    do: search(:dense, vector, Keyword.put(opts, :using, QdrantLayout.float16()))

  # Its hits, a failure and a crash are all dropped: this is a time only.
  defp time_warm(vector, opts, base) do
    _ = timed(:dense4_warm, base, vector, opts, using: QdrantLayout.turbo4())
    :ok
  catch
    kind, reason -> warn("4-bit shadow compare has no warm time", kind, reason)
  end

  # A search given no slot took no time, so only one that ran has a duration.
  defp timed(name, base, vector, opts, how) do
    {us, result} = :timer.tc(fn -> search(name, vector, Keyword.merge(opts, how)) end)

    if not match?({:failed, _name, :search_busy}, result) do
      status = if match?({:ok, _hits}, result), do: :ok, else: :error
      labels = Map.merge(base, %{vector: name, status: status})
      :telemetry.execute(@duration, %{ms: us / 1000}, labels)
    end

    result
  end

  defp search(name, vector, opts) do
    case Gate.try_qdrant(fn -> Qdrant.search(Qdrant.collection_name(), vector, opts) end) do
      {:ok, hits} -> {:ok, hits}
      {:error, reason} -> {:failed, name, reason}
    end
  end

  # The exact search's hits, or nil when the union has to do: the account is
  # too large to read, its size is not known, or the search failed.
  defp exact(vector, opts, %{size: size} = base) when size in [:under_5k, :under_25k] do
    case timed(:exact, base, vector, opts, using: QdrantLayout.float16(), exact: true) do
      {:ok, hits} -> {:ok, hits, :none}
      {:failed, _name, :search_busy} = busy -> busy
      {:failed, name, _reason} -> {:ok, nil, name}
    end
  end

  defp exact(_vector, _opts, _base), do: {:ok, nil, :none}

  # The exact similarity of every point listed: the exact search's own, and
  # one more exact search over just the points it did not return.
  defp scores(vector, opts, exact, listed) do
    known = Map.new(exact, &score/1)

    case Enum.reject(Shadow.point_ids(listed), &is_map_key(known, &1)) do
      [] ->
        {:ok, known}

      missing ->
        only = [
          using: QdrantLayout.float16(),
          exact: true,
          point_ids: missing,
          limit: length(missing)
        ]

        with {:ok, hits} <- search(:scores, vector, Keyword.merge(opts, only)),
             do: {:ok, Map.merge(known, Map.new(hits, &score/1))}
    end
  end

  defp score(hit), do: {to_string(hit.qdrant_id), hit.score}

  # Points by their exact similarity, best first.
  defp ranked(scores) do
    for {id, score} <- Enum.sort_by(scores, fn {id, score} -> {-score, id} end),
        do: %{qdrant_id: id, score: score}
  end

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

  # A check's control sizes are held against the union too, so that the large
  # sizes, which have no other reference, can be read against the same thing.
  defp against_union(meaning, scores, %{source: :check, reference: :exact} = labels) do
    listed = Shadow.point_ids(top(meaning.dense) ++ top(meaning.dense4))
    union = %{meaning | best: scores |> Map.take(listed) |> ranked()}
    labels = %{labels | reference: :union}

    :ok = agreement(:meaning, union, labels)
    similarity(union, scores, labels)
  end

  defp against_union(_meaning, _scores, _labels), do: :ok

  # The nearest to what the user saw, for the note they open next. Nothing
  # when a hybrid search's keyword read failed: they saw no meaning-only list.
  # Nor for a check, whose user searched for nothing. The numbers are out by
  # now, so a failure here is not the compare's.
  defp remember(:check, _user_id, _lists), do: :ok
  defp remember(:live, _user_id, nil), do: :ok

  defp remember(:live, user_id, lists) do
    Shadow.remember(user_id, top(lists.dense4), top(lists.dense), :dense4)
  catch
    kind, reason -> warn("4-bit shadow compare not kept for the next open", kind, reason)
  end

  defp agreement(stage, lists, labels) do
    best = Shadow.point_ids(top(lists.best))

    for name <- [:dense, :dense4] do
      quality = Shadow.quality(Shadow.point_ids(top(lists[name])), best)

      :telemetry.execute(
        @agreement,
        %{top5_pct: quality.overlap_top5_pct, top10_pct: quality.overlap_pct},
        Map.merge(labels, %{vector: name, stage: stage, top1: quality.top1})
      )
    end

    :ok
  end

  # Both sums stand for the reference's number of hits, so a hit a search
  # lacks counts 0. No ratio when the reference's sum is not positive.
  defp similarity(lists, scores, labels) do
    best = sum(lists.best, scores)

    for name <- [:dense, :dense4], best > 0 do
      :telemetry.execute(
        @similarity,
        %{per_10k: round(10_000 * sum(lists[name], scores) / best)},
        Map.put(labels, :vector, name)
      )
    end

    :ok
  end

  defp sum(hits, scores),
    do: hits |> top() |> Shadow.point_ids() |> Enum.map(&Map.get(scores, &1, 0)) |> Enum.sum()

  defp top(hits), do: Enum.take(hits, @top)

  # 0 is a count that failed.
  defp size(user_id) do
    case Search.tenant_points(%{id: user_id}) do
      0 -> :unknown
      n -> size_step(n)
    end
  end

  @doc """
  The `size` label of an account with `points` points.

  25,000 is the exact search's ceiling: 51 MB of 2,048-byte vectors, 0.4 s
  at an assumed 125 MB/s. 5,000 is about where Qdrant stops comparing every
  16-bit vector and walks the graph.
  """
  @spec size_step(pos_integer()) :: :under_5k | :under_25k | :under_100k | :over_100k
  def size_step(points) when points < 5_000, do: :under_5k
  def size_step(points) when points < 25_000, do: :under_25k
  def size_step(points) when points < 100_000, do: :under_100k
  def size_step(_points), do: :over_100k
end
