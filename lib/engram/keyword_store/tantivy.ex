defmodule Engram.KeywordStore.Tantivy do
  @moduledoc """
  Keyword store backend #2 (search storage roadmap P2): the kwsearch service,
  a Tantivy index of hashed per-user term counts (`native/kwsearch`).

  Not colocated. Writes go through the transactional outbox `keyword_feed`
  (`Engram.KeywordStore.Tantivy.Feed`), in the same Postgres transaction as
  the chunk rows they mirror, and kwsearch applies them in commit-safe order.
  Reads call kwsearch over HTTPS with a signed per-request token
  (`Engram.KeywordStore.Tantivy.Client`).

  `hybrid_search/3` runs the dense leg (the vector collection) and the
  keyword leg (kwsearch) in parallel and fuses them by point id
  (`Engram.Vector.Qdrant.fuse/4`). A keyword leg that fails or times out
  reads the caller's `on_down` store instead (the sparse store, while it is
  written: `Engram.KeywordStore`) and counts
  `[:engram, :search, :keyword_fallback]`. With no `on_down`, `search/3`
  (keyword mode) returns `{:error, :keyword_degraded}`, never an empty list,
  and hybrid goes dense-only, as it does when `on_down` fails too. While the
  kwsearch circuit breaker is open (`Tantivy.Breaker`) no leg starts: the
  same fallback runs at once, counted with reason `breaker_open`. The other
  way round, a vector store outage beside a kwsearch leg that answered is
  `{:dense_down, reason, hits}`: the caller answers with the keyword hits.

  Written beside the sparse store while `:keyword_feed` is on (dual-write)
  and read while `:keyword_read` is `:tantivy` (`Engram.KeywordStore`). Not
  a sparse store itself: `Engram.KeywordStore.sparse_written?/0` says whether
  the sparse store is written too. SaaS only; self-host sets neither key (roadmap D11, P2 task 7).
  """

  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy.Breaker
  alias Engram.KeywordStore.Tantivy.Client
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.KeywordStore.Tantivy.Gens
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Logger.Metadata
  alias Engram.Native
  alias Engram.Search.VectorOutage
  alias Engram.Vaults
  alias Engram.Vector.FilterId
  alias Engram.Vector.Qdrant

  require Logger

  @typedoc "Reads the store that answers while kwsearch is down; nil when there is none."
  @type on_down :: (-> {:ok, [map()]} | {:error, term()}) | nil

  @typedoc "The vector store is down (`reason`); `hits` is the ranked kwsearch leg, no vectors."
  @type dense_down :: {:dense_down, reason :: term(), hits :: [map()]}

  @doc """
  Term counts per new chunk (before the transaction); `in_commit/3` writes
  them. Each chunk's terms are one binary when the key names one
  generation, else a map of generation to its column (`Feed` writes each
  generation its own). Gen 1 always gets today's v1 column, byte for byte;
  gen 2 on the v2 column with word pairs. One encode makes both (gen 1 is
  the v2 column's body section) when every generation tokenizes with one
  stemmer; a note with no language while gen 2 is written tokenizes gen 1
  raw and gen 2 with its script stems (`FeedKey.language/2`), one encode
  each.
  """
  @spec feed_terms([map()], FeedKey.t()) :: [
          {String.t(), binary() | %{pos_integer() => binary()}}
        ]
  def feed_terms([], _key), do: []

  def feed_terms(entries, %FeedKey{gens: gens} = key) do
    per_language =
      for {language, gens} <- Enum.group_by(gens, &FeedKey.language(key, &1)) do
        v2 = Enum.any?(gens, &Gens.v2?/1)

        {gens, v2, entries |> columns(key, language, v2) |> with_merged(entries, v2)}
      end

    entries
    |> Enum.with_index()
    |> Enum.map(fn {%{id: id}, i} ->
      by_gen =
        for {gens, v2, columns} <- per_language,
            terms = elem(columns, i),
            gen <- gens,
            do: {gen, column(terms, v2, gen)}

      case by_gen do
        [{_gen, terms}] -> {id, terms}
        by_gen -> {id, Map.new(by_gen)}
      end
    end)
  end

  # One column per entry for `language` (v1, or v2 with word pairs), as a
  # tuple in entry order. An entry the sparse encode already counted carries
  # `:terms` (one tokenizing pass, review #13) in the key's own language and
  # format; any other language tokenizes its text (`Indexing` then counts
  # none, `FeedKey.one_language?/1`). A seed section's entry carries empty
  # terms (security F3, `Engram.Indexing`): a doc with no terms, so
  # kwsearch's point set still equals the chunk rows (the reconcile's
  # digest, `Tantivy.Digest`).
  defp columns(entries, %FeedKey{filter_key: filter_key} = key, language, v2) do
    texts = for e <- entries, not reuse?(e, key, language), do: Map.fetch!(e, :text)

    packed =
      if texts == [],
        do: [],
        else: Native.keyword_feed_terms(texts, filter_key, language, v2: v2)

    {columns, []} =
      Enum.map_reduce(entries, packed, fn e, rest ->
        if reuse?(e, key, language), do: {e.terms, rest}, else: {hd(rest), tl(rest)}
      end)

    List.to_tuple(columns)
  end

  # A v2 column also carries the chunk's merged flag (`:merged`, from
  # `Engram.Indexing.keyword_entry/3`), set on the body and pair column by
  # the codec's owner (`Native.kwfeed_merged/1`, header bytes only). A v1
  # column has no flag; a seed section has none.
  defp with_merged(columns, _entries, false), do: columns

  defp with_merged(columns, entries, true) do
    entries
    |> Enum.with_index()
    |> Enum.reduce(columns, fn {e, i}, acc ->
      column = elem(acc, i)

      if column != <<>> and Map.get(e, :merged, false),
        do: put_elem(acc, i, Native.kwfeed_merged(column)),
        else: acc
    end)
  end

  defp reuse?(%{terms: <<>>}, _key, _language), do: true
  defp reuse?(%{terms: _}, %FeedKey{language: language}, language), do: true
  defp reuse?(%{text: _}, _key, _language), do: false

  # Generation `gen`'s column from one encoded `v2` or v1: a v2 column's
  # body section (today's v1 bytes) for gen 1. Empty terms (a seed
  # section, security F3) are an empty v1 column, an empty v2 doc from gen
  # 2 on.
  defp column(<<>>, _v2, gen), do: if(Gens.v2?(gen), do: Ranking.empty_v2(), else: <<>>)
  defp column(terms, true, gen), do: if(Gens.v2?(gen), do: terms, else: Ranking.v1_of(terms))
  defp column(terms, false, _gen), do: terms

  @doc "The index pass's rows, in its chunk-row transaction: `keep` is authoritative."
  @spec in_commit(map(), [String.t()], [{String.t(), binary()}]) :: :ok
  def in_commit(scope, keep, upserts), do: Feed.note_pass(scope, {:given, keep}, upserts)

  @doc """
  A rewrite of existing points (resparse, DEK re-key), outside any index
  pass: the keep set is read under the note lock in the feed's own
  transaction, and an upsert for a point no longer in it is dropped, so a
  pass that committed since the caller read its chunks is never undone.
  """
  @spec upsert(map(), [map()], FeedKey.t()) :: :ok
  def upsert(scope, entries, key),
    do: Feed.note_pass(scope, :current, feed_terms(entries, key))

  # No tenant: OrphanSweep's tenant-less point pass. kwsearch's own orphan
  # pass covers those (roadmap P2 task 3), so this names no shard.
  @spec delete_points(String.t() | nil, [String.t()]) :: :ok
  def delete_points(nil, _ids), do: :ok
  def delete_points(user_id, ids), do: Feed.delete_points(user_id, ids)

  @doc """
  Only a `:deleted` note (trash, hard delete) writes a delete and the
  deletion log. A `:rebuild` purge and a `:replaced` floor cleanup are
  covered by the index pass's own `delete_note_except`, written in its
  chunk-row transaction under the note lock; a second delete with a keep set
  read before that commit would carry a newer stamp and an older set.
  """
  @spec delete_note(String.t(), String.t(), term(), [String.t()], atom()) :: :ok
  def delete_note(user_id, vault_id, note_id, _keep, :deleted),
    do: Feed.delete_note(%{user_id: user_id, vault_id: vault_id, note_id: note_id})

  def delete_note(_user_id, _vault_id, _note_id, _keep, _reason), do: :ok

  @doc "A vault tombstone on the purge only; a reversible `:soft` drop writes nothing."
  @spec delete_vault(String.t(), String.t(), atom()) :: :ok
  def delete_vault(user_id, vault_id, :purge), do: Feed.delete_vault(user_id, vault_id)
  def delete_vault(_user_id, _vault_id, :soft), do: :ok

  @doc """
  A user tombstone on the purge only, under the canonical id: OrphanSweep
  passes every spelling it found (undashed, upper case), and each spelling
  of one user writes it once. A string that is no uuid at all names no
  tenant and writes nothing.
  """
  @spec delete_user(String.t(), atom()) :: :ok
  def delete_user(_user_id, :soft), do: :ok

  def delete_user(user_id, :purge) do
    # The spelling OrphanSweep compares in (`FilterId.canonical/1`), since
    # `Ecto.UUID.cast/1` alone refuses the vector store's undashed `u`.
    case user_id |> FilterId.canonical() |> Ecto.UUID.cast() do
      {:ok, id} -> Feed.delete_user(id)
      :error -> :ok
    end
  end

  @doc """
  Keyword-only search. A failed kwsearch leg (down, timed out, rebuilding,
  or raised, as Finch does on a saturated pool) runs `on_down` and counts `outcome: :sparse`; with no `on_down` it
  returns `{:error, :keyword_degraded}` and counts that outcome.
  """
  @spec search(map(), keyword(), on_down()) :: {:ok, [map()]} | {:error, term()}
  def search(sparse, search_opts, on_down \\ nil) do
    case sparse |> start_leg(search_opts) |> await_leg() do
      {:ok, hits} ->
        {:ok, with_vectors(hits, search_opts)}

      {:error, reason} when is_function(on_down, 0) ->
        _ = fallback(reason, :sparse)
        on_down.()

      {:error, reason} ->
        fallback(reason, :keyword_degraded)
    end
  end

  @doc """
  kwsearch answers ids and scores. A keyword-only search that diversifies
  (`with_vector: true`, set by `Engram.Search` when MMR runs) needs each
  hit's dense vector, which the sparse store returns with its hits: one
  batched retrieve by point id (`Qdrant.attach_vectors/2`, as hybrid
  fusion does). A hit the vector service lacks, or a failed retrieve,
  leaves `vector: nil`; MMR scores such a hit by relevance alone
  (`Engram.Search.MMR`), so the page still answers. A quoted search calls
  this for its pool, after the phrase check. Once this search has seen the
  vector store down, it does not ask again.
  """
  @spec with_vectors([map()], keyword()) :: [map()]
  def with_vectors([], _search_opts), do: []

  def with_vectors(hits, search_opts) do
    if Keyword.get(search_opts, :with_vector, false) and not VectorOutage.marked?(search_opts) do
      case Qdrant.attach_vectors(nil, hits) do
        {:ok, hits} ->
          hits

        {:error, reason} ->
          _ = if VectorOutage.outage?(reason), do: VectorOutage.mark(search_opts)

          Logger.warning(
            "keyword hits without dense vectors",
            Metadata.with_category(:warning, :search, reason: Metadata.safe_reason(reason))
          )

          Enum.map(hits, &Map.put(&1, :vector, nil))
      end
    else
      hits
    end
  end

  @spec hybrid_search(term(), map(), keyword(), on_down()) ::
          {:ok, [map()]} | dense_down() | {:error, term()}
  def hybrid_search(dense, sparse, search_opts, on_down \\ nil) do
    with {:ok, legs} <- hybrid_legs(dense, sparse, search_opts, on_down),
         do: Qdrant.fuse(nil, legs, Keyword.get(search_opts, :limit, 5), search_opts)
  end

  # The longest a hybrid search waits for `on_down`. Its own limit, not
  # kwsearch's: lowering `KWSEARCH_TIMEOUT_MS` must not cut the fallback too.
  @down_timeout_ms 1_100

  @doc """
  `hybrid_search/4`'s legs (dense, then keyword), unfused. A failed kwsearch
  leg is replaced by `on_down`'s hits (`outcome: :hybrid_sparse`); only when
  that fails too, or is nil, is the dense leg alone (`:dense_only`).

  Added latency: with the breaker open `on_down` runs beside the dense leg,
  so none past the slower of the two. Else it starts once kwsearch has
  failed, at worst after its timeout, and may take #{@down_timeout_ms} ms more: about 2.2 s
  in all by default, in one search-gate slot. A kwsearch that is slow but
  answers now and then keeps the breaker closed, so this can repeat.

  A dense leg lost to an outage (`VectorOutage.outage?/1`) beside a kwsearch
  leg that answered is `{:dense_down, reason, hits}`. Any other dense error,
  or both legs failing, is the dense error. A vector store that hangs costs
  its request timeout (`Qdrant.req_opts/1`, 5 s).
  """
  @spec hybrid_legs(term(), map(), keyword(), on_down()) ::
          {:ok, [[map()]]} | dense_down() | {:error, term()}
  def hybrid_legs(dense, sparse, search_opts, on_down \\ nil) do
    keyword = start_leg(sparse, search_opts)
    down = if keyword == :breaker_open, do: start_down(on_down)
    dense_leg = Qdrant.search(nil, dense, Keyword.put(search_opts, :with_vector, false))
    keyword = await_leg(keyword)

    case {dense_leg, keyword} do
      {{:ok, dense_hits}, {:ok, hits}} ->
        {:ok, [dense_hits, hits]}

      {{:ok, dense_hits}, {:error, reason}} ->
        {outcome, legs} = await_down(down || start_down(on_down))
        _ = fallback(reason, outcome)
        {:ok, [dense_hits | legs]}

      # The keyword leg is another server: it answers alone.
      {{:error, reason} = error, {:ok, hits}} ->
        if VectorOutage.outage?(reason), do: {:dense_down, reason, hits}, else: error

      {error, _keyword} ->
        _ = if down, do: Task.shutdown(down, :brutal_kill)
        error
    end
  end

  # `on_down` for a hybrid leg, in a bounded task of its own: a sparse store
  # that is slow, busy or raising must cost the search its keyword hits,
  # never its dense answer.
  defp start_down(nil), do: nil
  defp start_down(on_down), do: Task.Supervisor.async_nolink(Engram.TaskSupervisor, on_down)

  defp await_down(nil), do: {:dense_only, []}

  defp await_down(task) do
    case yield_leg(task, @down_timeout_ms) do
      {:ok, {:ok, hits}} -> {:hybrid_sparse, [hits]}
      _failed -> {:dense_only, []}
    end
  end

  # A leg's task result, `{:exit, _}`, or nil past `ms`.
  defp yield_leg(task, ms), do: Task.yield(task, ms) || Task.shutdown(task, :brutal_kill)

  # The kwsearch leg of a live search, keyword-only and hybrid alike: in an
  # unlinked task bounded by the client timeout, so a raise (Finch raises on
  # a saturated pool), a crash or a hang is a failed leg the caller falls
  # back from, never the search's own error (`Search.Gate.pool_busy/2` would
  # read that pool raise as a busy vector store). With the breaker open no
  # task starts and the leg is a failure at once (no timeout to wait out).
  defp start_leg(sparse, search_opts) do
    case Breaker.acquire() do
      {:ok, ticket} ->
        task =
          Task.Supervisor.async_nolink(Engram.TaskSupervisor, fn ->
            keyword_leg(sparse, search_opts)
          end)

        {ticket, task}

      :open ->
        :breaker_open
    end
  end

  defp await_leg(:breaker_open), do: {:error, :breaker_open}

  defp await_leg({ticket, task}) do
    leg =
      case yield_leg(task, timeout() + 100) do
        {:ok, :no_request} -> :no_request
        {:ok, {:ok, _hits} = ok} -> ok
        other -> {:error, reason(other)}
      end

    :ok = Breaker.release(ticket, leg)
    answer(leg)
  end

  @doc """
  The keyword leg alone, with no fallback accounting: the shadow compare's
  read (`Engram.KeywordStore.Shadow`), whose failures are its own metric.
  Behind the same breaker as live legs: `{:error, :breaker_open}` while it
  is open, and its failures count toward opening it.
  """
  @spec keyword_hits(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def keyword_hits(sparse, search_opts) do
    case Breaker.acquire() do
      {:ok, ticket} ->
        leg = keyword_leg(sparse, search_opts)
        :ok = Breaker.release(ticket, leg)
        answer(leg)

      :open ->
        {:error, :breaker_open}
    end
  end

  # No active vault: nothing to read, so no request (kwsearch would answer
  # 400 to an empty list, counted as a fallback). `:no_request`, not an
  # empty answer, so the breaker never reads it as kwsearch being healthy.
  defp keyword_leg(sparse, search_opts) do
    user_id = Keyword.fetch!(search_opts, :user_id)

    case vault_ids(to_string(user_id), Keyword.get(search_opts, :vault_id)) do
      [] ->
        :no_request

      vaults ->
        opts = Keyword.put(search_opts, :pairs, Map.get(sparse, :pairs))
        Client.search(to_string(user_id), vaults, sparse.indices, opts)
    end
  end

  defp answer(:no_request), do: {:ok, []}
  defp answer(result), do: result

  defp reason({:ok, {:error, reason}}), do: reason
  defp reason({:exit, _}), do: :kwsearch_crashed
  defp reason(nil), do: :timeout

  # Bounded reason only (`Client.reason_label/1`), never a response body. A
  # leg the open breaker refused logs nothing: the breaker logged opening.
  defp fallback(reason, outcome) do
    label = Client.reason_label(reason)

    if reason != :breaker_open do
      Logger.warning(
        "keyword leg failed: #{outcome}",
        Metadata.with_category(:warning, :search, reason: label)
      )
    end

    :telemetry.execute([:engram, :search, :keyword_fallback], %{count: 1}, %{
      outcome: outcome,
      reason: label
    })

    {:error, :keyword_degraded}
  end

  @doc """
  `sparse` for the generation the keyword leg reads: from gen 2 on
  (`Gens.v2?/1`) with the query's word pairs (`:pairs`), stemmed as
  `language` (`LangDetect.for_query/1`, the same in every generation).
  Unchanged for a gen 1 read, which pays no extra tokenizing. Only the
  kwsearch leg reads `:pairs`; the sparse store reads `indices` and
  `values` alone.
  """
  @spec with_query_pairs(map(), String.t(), binary(), atom()) :: map()
  def with_query_pairs(sparse, query, filter_key, language) do
    if Gens.v2?(Gens.read_gen()) do
      query = String.slice(query, 0, Engram.KeywordIndex.QdrantSparse.query_chars())
      phrases = Engram.KeywordIndex.quoted_phrases(query)
      Map.put(sparse, :pairs, Native.keyword_query_pairs(query, filter_key, language, phrases))
    else
      sparse
    end
  end

  defp timeout, do: Keyword.get(Engram.ServiceConfig.get(:kwsearch, []), :timeout_ms, 1_000)

  # The token names the vaults the request may read. No vault scope (an
  # all-vaults search) means the user's active vaults, never an empty list.
  defp vault_ids(user_id, nil), do: Enum.map(Vaults.active_vault_ids(user_id), &to_string/1)
  defp vault_ids(_user_id, ids), do: ids |> List.wrap() |> Enum.map(&to_string/1)
end
