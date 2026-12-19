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
  leaves the search dense-only and counts
  `[:engram, :search, :keyword_fallback]`; `search/3` (keyword mode) reads
  its `on_down` store instead (the sparse store, while it is written:
  `Engram.KeywordStore.search/2`), or with none returns
  `{:error, :keyword_degraded}`, never an empty list. While the kwsearch
  circuit breaker is open (`Tantivy.Breaker`) no leg starts: the same
  fallback runs at once, counted with reason `breaker_open`.

  Written beside the sparse store while `:keyword_feed` is on (dual-write)
  and read while `:keyword_read` is `:tantivy` (`Engram.KeywordStore`). Not
  a sparse store itself: the sparse store is always written. SaaS only;
  self-host sets neither key (roadmap D11, P2 task 7).
  """

  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Tantivy.Breaker
  alias Engram.KeywordStore.Tantivy.Client
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.KeywordStore.Tantivy.Gens
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Logger.Metadata
  alias Engram.Native
  alias Engram.Vaults
  alias Engram.Vector.FilterId
  alias Engram.Vector.Qdrant

  require Logger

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

        {gens, v2,
         entries |> columns(key, language, v2) |> with_fields(entries, key, language, v2)}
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

  # A v2 column also carries the chunk's heading terms and merged flag
  # (`:heads`, `:merged`, from `Engram.Indexing.keyword_entry/3`), set on
  # the body and pair column in one more native pass over just those
  # entries. A v1 column carries neither; a seed section has neither.
  defp with_fields(columns, _entries, _key, _language, false), do: columns

  defp with_fields(columns, entries, %FeedKey{filter_key: filter_key}, language, true) do
    todo =
      for {e, i} <- Enum.with_index(entries),
          elem(columns, i) != <<>>,
          Map.get(e, :heads, "") != "" or Map.get(e, :merged, false),
          do: {i, {elem(columns, i), Map.get(e, :heads, ""), Map.get(e, :merged, false)}}

    if todo == [] do
      columns
    else
      done = Native.keyword_feed_fields(Enum.map(todo, &elem(&1, 1)), filter_key, language)

      todo
      |> Enum.zip(done)
      |> Enum.reduce(columns, fn {{i, _}, column}, acc -> put_elem(acc, i, column) end)
    end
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
  @spec search(map(), keyword(), (-> {:ok, [map()]} | {:error, term()}) | nil) ::
          {:ok, [map()]} | {:error, term()}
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

  # kwsearch answers ids and scores. A keyword-only search that diversifies
  # (`with_vector: true`, set by `Engram.Search` when MMR runs) needs each
  # hit's dense vector, which the sparse store returns with its hits: one
  # batched retrieve by point id (`Qdrant.attach_vectors/2`, as hybrid
  # fusion does). A hit the vector service lacks, or a failed retrieve,
  # leaves `vector: nil`; MMR scores such a hit by relevance alone
  # (`Engram.Search.MMR`), so the page still answers.
  defp with_vectors([], _search_opts), do: []

  defp with_vectors(hits, search_opts) do
    if Keyword.get(search_opts, :with_vector, false) do
      case Qdrant.attach_vectors(nil, hits) do
        {:ok, hits} ->
          hits

        {:error, reason} ->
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

  @spec hybrid_search(term(), map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def hybrid_search(dense, sparse, search_opts) do
    with {:ok, legs} <- hybrid_legs(dense, sparse, search_opts),
         do: Qdrant.fuse(nil, legs, Keyword.get(search_opts, :limit, 5), search_opts)
  end

  @doc "`hybrid_search/3`'s legs (dense, then keyword unless it failed), unfused."
  @spec hybrid_legs(term(), map(), keyword()) :: {:ok, [[map()]]} | {:error, term()}
  def hybrid_legs(dense, sparse, search_opts) do
    keyword = start_leg(sparse, search_opts)
    dense_leg = Qdrant.search(nil, dense, Keyword.put(search_opts, :with_vector, false))
    keyword = await_leg(keyword)

    with {:ok, dense_hits} <- dense_leg do
      case keyword do
        {:ok, hits} ->
          {:ok, [dense_hits, hits]}

        {:error, reason} ->
          _ = fallback(reason, :dense_only)
          {:ok, [dense_hits]}
      end
    end
  end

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
      case Task.yield(task, timeout() + 100) || Task.shutdown(task, :brutal_kill) do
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
        indices = Map.get(sparse, :vnext_indices, sparse.indices)
        Client.search(to_string(user_id), vaults, indices, opts)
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
  (`Gens.v2?/1`) with the query's word pairs (`:pairs`), and, when the
  query's gen 2 stemmer differs from its gen 1 one (`languages`,
  `LangDetect.for_query_gens/1`: confident Malay as `:id`), its gen 2
  terms (`:vnext_indices`), the stems a gen 2 note has. Unchanged for a
  gen 1 read, which pays no extra tokenizing. Only the kwsearch leg reads
  those keys; the sparse store reads `indices` and `values` alone.
  """
  @spec with_query_pairs(map(), String.t(), binary(), {atom(), atom()}) :: map()
  def with_query_pairs(sparse, query, filter_key, {language, vnext}) do
    if Gens.v2?(Gens.read_gen()) do
      query = String.slice(query, 0, Engram.KeywordIndex.QdrantSparse.query_chars())
      phrases = Engram.KeywordIndex.quoted_phrases(query)
      pairs = Native.keyword_query_pairs(query, filter_key, vnext, phrases)
      sparse = Map.put(sparse, :pairs, pairs)

      if vnext == language,
        do: sparse,
        else:
          Map.put(
            sparse,
            :vnext_indices,
            Engram.KeywordIndex.QdrantSparse.encode_query(query, filter_key, vnext).indices
          )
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
