defmodule Engram.KeywordStore do
  @moduledoc """
  Where the keyword leg of search is STORED and searched (roadmap D4, P1).

  `Engram.KeywordIndex` is the codec (plaintext -> HMAC-keyed sparse
  vector). This is the storage seam: every write, delete and search of
  keyword data goes through these functions, so a backend can be added or
  retired without touching the callers.

  ## Write set and read store (roadmap P2 task 8)

  Writes and reads are configured apart, so the Tantivy rollout runs in
  reversible steps:

    * The sparse store (`:keyword_store`, a module implementing this
      behaviour, default `Engram.KeywordStore.QdrantSparse`) is written
      unless `keyword_sparse_write` is false AND searches read kwsearch
      (`sparse_written?/0`, the last P2 step). Every write goes through
      `index/3` and `upsert/3`, so that one check stops all of them; the
      feed, the points and their dense vectors are written as before.
    * `:keyword_feed` (default false) ALSO writes the kwsearch feed
      (`Engram.KeywordStore.Tantivy`, a transactional outbox): dual-write.
    * `:keyword_read` (`:sparse`, the default, or `:tantivy`) picks the store
      searches read (`read/0`): `KEYWORD_READ` at boot, then the
      `keyword_read` flag at runtime. `:tantivy` reads kwsearch only while
      the feed is on. Rolling reads back to the sparse store is a config
      flip while it is still written. Which kwsearch index a read asks
      for is `:kwsearch_read_gen` (`Tantivy.Gens`), a separate key.

  `drop_sparse_vectors/2` then deletes the stored vectors, which has no undo
  short of rewriting them all (`docs/context/qdrant-keyword-vector-drop.md`).
  Qdrant answers 400 to a write or search naming a vector the collection
  does not have, so with the feed on both `read/0` and `sparse_written?/0`
  check that it is there: after a drop no flag can break indexing or search.

  Self-host never sets any of these keys, so it writes and reads the sparse
  store only, exactly as before the seam. All of them read through
  `Engram.ServiceConfig` (per-process overridable in tests).

  ## kwsearch down

  While reads are `:tantivy`, a search whose kwsearch leg is down, times out
  or is rebuilding (it answers 503 `not_ready` until rebuilt) reads the
  sparse store for that leg instead, because it is still written
  (`sparse_written?/0`, the one switch: `on_down/2`). It counts
  `[:engram, :search, :keyword_fallback]` with a bounded `reason`, the
  alert's signal, and `outcome: :sparse` (keyword mode) or `:hybrid_sparse`.

  Once sparse writes stop there is nothing to fall back to. A keyword-mode
  `search/2` returns `{:error, :keyword_degraded}`, which the REST API
  answers 503 `keyword_search_unavailable` and MCP as the same copy
  (`Engram.Search.keyword_unavailable_message/0`). Hybrid never fails on
  kwsearch: it goes dense-only (`outcome: :dense_only`), as it also does
  when the sparse leg fails too (`Tantivy.hybrid_legs/4`).

  ## The vector store down

  kwsearch is a separate server, so while reads are `:tantivy` it still
  answers. Hybrid then returns `{:dense_down, reason, hits}` and
  `Engram.Search` answers with the keyword hits, loudly
  (`Engram.Search.VectorOutage`). The sparse store lives in the vector
  store, so with reads on `:sparse` a search fails with it.

  ## The sparse store is colocated

  `QdrantSparse` keeps keyword data on the dense point: `index/2` returns
  the named vectors to put on each point, its deletes are no-ops (the dense
  delete at the same call site removes the point), and `hybrid_search/3`
  runs both legs in one Qdrant batch request.

  ## Filter contract (`search/2`, `hybrid_search/3`)

  `search_opts` is the keyword list `Engram.Search` builds: `:user_id`, the
  vault scope (`:vault_id`, one id or a list; absent for all of the user's
  vaults), `:note_scope` (`{:ids, ids}` or `{:exclude, ids}`, up to
  `Engram.Vector.Qdrant.max_note_ids/0`), and `:limit` up to
  `Engram.Vector.Qdrant.max_page/0`. Results are `%{qdrant_id, score}` maps
  keyed by the chunk's point id, the id space fusion merges on.
  """

  alias Engram.Cluster.Readiness
  alias Engram.KeywordIndex
  alias Engram.KeywordStore.FeedKey
  alias Engram.KeywordStore.Shadow
  alias Engram.KeywordStore.Tantivy
  alias Engram.Search.VectorOutage
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Vector.Qdrant

  # How long a node must have been up before the vectors may be dropped.
  @quiet_ms :timer.minutes(10)

  @type user_id :: String.t() | Ecto.UUID.t()
  @type point_id :: String.t()

  @typedoc """
  One chunk's keyword vector, keyed by its point id. `:text` (the encoded
  `context_text`) is present only while the feed is written, which
  re-counts it.
  """
  @type entry :: %{
          required(:id) => point_id(),
          required(:sparse) => KeywordIndex.packed_sparse(),
          optional(:text) => String.t()
        }

  @typedoc "The note the entries of one write belong to."
  @type scope :: %{user_id: user_id(), vault_id: term(), note_id: term()}

  @typedoc """
  Why a whole note's keyword docs go: `:deleted` (trash, hard delete: the
  deletion log records it), `:rebuild` (a purge ahead of a re-index) or
  `:replaced` (after a floor pass committed its new point set).
  """
  @type note_reason :: :deleted | :rebuild | :replaced

  @typedoc """
  `:purge` is the irreversible delete (account or vault hard delete),
  `:soft` a reversible drop of the derived index (inactivity soft delete,
  the vault cleanup before its purge point).
  """
  @type kind :: :purge | :soft

  @type result :: :ok | {:error, term()}

  @doc "Index a note's new keyword docs; returns the named vectors per dense point."
  @callback index(scope(), [entry()]) :: {:ok, %{point_id() => map()}} | {:error, term()}

  @doc "Rewrite the keyword vectors of existing chunk points (resparse, DEK re-key)."
  @callback upsert(scope(), [entry()]) :: result()

  @doc """
  Delete the listed points. `user_id` nil means the tenant is unknown:
  OrphanSweep's point pass scans Qdrant ids with no payload.
  """
  @callback delete_points(user_id() | nil, [point_id()]) :: result()

  @doc "Delete one note's points except `keep` (empty: all of them)."
  @callback delete_note(user_id(), term(), term(), keep :: [point_id()], note_reason()) ::
              result()

  @callback delete_vault(user_id(), vault_id :: term(), kind()) :: result()
  @callback delete_user(user_id(), kind()) :: result()

  @doc "Keyword-only search."
  @callback search(KeywordIndex.sparse(), search_opts :: keyword()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "Dense + keyword fused by point id (`Search.Fusion.hybrid/2`)."
  @callback hybrid_search(dense :: term(), KeywordIndex.sparse(), search_opts :: keyword()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "`hybrid_search/3`'s two ranked legs (dense, keyword), unfused."
  @callback hybrid_legs(dense :: term(), KeywordIndex.sparse(), search_opts :: keyword()) ::
              {:ok, [[map()]]} | {:error, term()}

  @doc "The sparse store: written while `sparse_written?/0`, read while `read/0` is `:sparse`."
  @spec impl() :: module()
  def impl, do: ServiceConfig.get(:keyword_store, Engram.KeywordStore.QdrantSparse)

  @doc "True when the kwsearch feed is written (dual-write)."
  @spec feed?() :: boolean()
  def feed?, do: ServiceConfig.get(:keyword_feed, false) == true

  @doc """
  True while the sparse store is written, so a kwsearch outage can fall
  back to it and the shadow compare has something to compare with.

  The `keyword_sparse_write` flag (default true) set to false stops the
  writes, and is IGNORED unless `read/0` is `:tantivy`: the store searches
  read is always written. Moving reads back to `:sparse` resumes the writes
  by itself, but notes written in between hold no sparse vector, and those of
  a user whose DEK was rotated one under the retired key. Their stamp says so
  (`Engram.KeywordStore.SparseGap`) and they are refreshed once writes are
  back on: wait for that BEFORE reads move back (the runbook named in the
  moduledoc). Neither flip re-embeds: chunk fingerprints do not cover the
  keyword vector.
  """
  @spec sparse_written?() :: boolean()
  def sparse_written? do
    cond do
      read() == :sparse -> true
      ServiceConfig.get(:keyword_sparse_write, true) == false -> false
      true -> Qdrant.keyword_vector?()
    end
  end

  @doc """
  Delete every stored sparse vector (`Qdrant.drop_keyword_vector/2`).
  IRREVERSIBLE: follow `docs/context/qdrant-keyword-vector-drop.md`.
  `confirm` is the collection's name, typed out. Refused while this node or
  any other still reads or writes them, or booted a moment ago
  (`sparse_quiet/0`): each node polls the flags for itself, and an older
  release does not know them. `opts` as
  `Engram.Cluster.Readiness.peers_report/4`, whose refusals it returns, plus
  `:before_delete` (`Qdrant.drop_keyword_vector/3`).
  """
  @spec drop_sparse_vectors(String.t(), keyword()) :: :ok | {:error, term()}
  def drop_sparse_vectors(confirm, opts \\ []) do
    {before_delete, opts} = Keyword.pop(opts, :before_delete, fn _info -> :ok end)
    col = Qdrant.collection_name()

    cond do
      confirm != col ->
        {:error, {:confirm_with, col}}

      sparse_written?() ->
        {:error, :sparse_store_in_use}

      sparse_quiet() != 1 ->
        {:error, :booted_recently}

      true ->
        case Readiness.peers_report(__MODULE__, :sparse_quiet, 1, opts) do
          :ok -> Qdrant.drop_keyword_vector(col, Qdrant.server_version(), before_delete)
          blocked -> {:error, blocked}
        end
    end
  end

  @doc """
  1 when this node neither reads nor writes the sparse store and has been up
  for 10 minutes, else 0: what `drop_sparse_vectors/2` asks every other node.
  Until its flags load a booting node writes the vectors again, and a job that
  began then can still be running.
  """
  @spec sparse_quiet() :: 0 | 1
  def sparse_quiet do
    {uptime_ms, _} = :erlang.statistics(:wall_clock)

    if Flags.settled?() and not sparse_written?() and
         uptime_ms >= ServiceConfig.get(:keyword_drop_quiet_ms, @quiet_ms),
       do: 1,
       else: 0
  end

  @doc """
  The store searches read: `:sparse` (default) or `:tantivy`.

  `:keyword_read` is `KEYWORD_READ` at boot (`:sparse` or `:tantivy`), then
  the `keyword_read` flag (`"sparse"` or `"tantivy"`: a reviewed flags PR on
  prod and staging, a DB row on self-host). It reads kwsearch only while
  this node writes the feed (`feed?/0`): a runtime switch can never point
  reads at an index nothing writes, nor turn feed writes on by itself. Nor
  can `:sparse` point them at dropped vectors: with the feed on and no
  keyword vector in the collection, reads stay on kwsearch.
  """
  @spec read() :: :sparse | :tantivy
  def read do
    cond do
      not feed?() -> :sparse
      ServiceConfig.get(:keyword_read, :sparse) in [:tantivy, "tantivy"] -> :tantivy
      Qdrant.keyword_vector?() -> :sparse
      true -> :tantivy
    end
  end

  @doc """
  The index pass's keyword write: the sparse store's vectors for each dense
  point, and (feed on) the feed's term counts to write in the chunk-row
  transaction (`in_commit/3`). Tokenizing runs here, before that
  transaction, so it holds no row lock. `key` is nil while the feed is off.
  `refeed`: points the pass keeps whose feed doc may hold other text; the
  sparse store never sees them.
  """
  @spec index(scope(), [entry()], FeedKey.t() | nil, [entry()]) ::
          {:ok, %{point_id() => map()}, term()} | {:error, term()}
  def index(scope, entries, key, refeed \\ []) do
    with {:ok, vectors} <-
           if(entries != [] and sparse_written?(),
             do: impl().index(scope, entries),
             else: {:ok, %{}}
           ) do
      {:ok, vectors, if(feed?(), do: Tantivy.feed_terms(entries ++ refeed, key))}
    end
  end

  @doc """
  Inside the index pass's chunk-row transaction (the note row is locked):
  `keep` is the note's full point set after the pass. The feed's rows commit
  or roll back with the chunk rows. A no-op while the feed is off.
  """
  @spec in_commit(scope(), [point_id()], term()) :: :ok
  def in_commit(scope, keep, pending),
    do: if(feed?(), do: Tantivy.in_commit(scope, keep, pending || []), else: :ok)

  @spec upsert(scope(), [entry()], FeedKey.t() | nil) :: result()
  def upsert(_scope, [], _key), do: :ok

  def upsert(scope, entries, key) do
    sparse = if sparse_written?(), do: impl().upsert(scope, entries), else: :ok
    both(sparse, fn -> Tantivy.upsert(scope, entries, key) end)
  end

  @spec delete_points(user_id() | nil, [point_id()]) :: result()
  def delete_points(_user_id, []), do: :ok

  def delete_points(user_id, ids),
    do:
      both(impl().delete_points(str(user_id), ids), fn ->
        Tantivy.delete_points(str(user_id), ids)
      end)

  @doc """
  An index pass's own stale points: the sparse store sees them like any
  point delete; the feed writes nothing, because the pass's
  `delete_note_except` (`in_commit/3`), written in its chunk-row transaction
  under the note lock with its stamp, already removes them. A second,
  unstamped delete in a transaction of its own could take a higher xid than
  a NEWER pass that re-minted the same content-derived id, and delete it
  (review #16).
  """
  @spec delete_pass_points(user_id(), [point_id()]) :: result()
  def delete_pass_points(_user_id, []), do: :ok
  def delete_pass_points(user_id, ids), do: impl().delete_points(str(user_id), ids)

  @spec delete_note(user_id(), term(), term(), [point_id()], note_reason()) :: result()
  def delete_note(user_id, vault_id, note_id, keep, reason) do
    {u, v} = {str(user_id), str(vault_id)}

    both(impl().delete_note(u, v, note_id, keep, reason), fn ->
      Tantivy.delete_note(u, v, note_id, keep, reason)
    end)
  end

  @spec delete_vault(user_id(), term(), kind()) :: result()
  def delete_vault(user_id, vault_id, kind) do
    {u, v} = {str(user_id), str(vault_id)}
    both(impl().delete_vault(u, v, kind), fn -> Tantivy.delete_vault(u, v, kind) end)
  end

  @spec delete_user(user_id(), kind()) :: result()
  def delete_user(user_id, kind),
    do:
      both(impl().delete_user(str(user_id), kind), fn ->
        Tantivy.delete_user(str(user_id), kind)
      end)

  # A sampled search also runs the kwsearch leg in the background and
  # records how its top 10 compares (`Shadow`, off by default); the reply
  # never waits for it. Reading kwsearch, a failed leg falls back to the
  # sparse store while it is written (moduledoc, "kwsearch down").
  @spec search(KeywordIndex.sparse(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def search(sparse, search_opts) do
    :ok = Shadow.maybe_compare(sparse, search_opts)

    case counted_read() do
      :tantivy ->
        Tantivy.search(sparse, search_opts, on_down(sparse, search_opts))

      :sparse ->
        impl().search(sparse, search_opts)
    end
  end

  @spec hybrid_search(term(), KeywordIndex.sparse(), keyword()) ::
          {:ok, [map()]} | Tantivy.dense_down() | {:error, term()}
  def hybrid_search(dense, sparse, search_opts) do
    :ok = Shadow.maybe_compare(sparse, search_opts)

    case counted_read() do
      :tantivy ->
        Tantivy.hybrid_search(dense, sparse, search_opts, hybrid_on_down(sparse, search_opts))

      :sparse ->
        impl().hybrid_search(dense, sparse, search_opts)
    end
  end

  @spec hybrid_legs(term(), KeywordIndex.sparse(), keyword()) ::
          {:ok, [[map()]]} | Tantivy.dense_down() | {:error, term()}
  def hybrid_legs(dense, sparse, search_opts) do
    case counted_read() do
      :tantivy ->
        Tantivy.hybrid_legs(dense, sparse, search_opts, hybrid_on_down(sparse, search_opts))

      :sparse ->
        impl().hybrid_legs(dense, sparse, search_opts)
    end
  end

  # The read that answers for a failed kwsearch leg, or nil once sparse
  # writes stop: the one place that turns the fallback off, for every mode.
  # nil too once this search saw the vector store down: the sparse store is
  # in it, so asking would only wait out a second timeout.
  defp on_down(sparse, search_opts) do
    if sparse_written?() and not VectorOutage.marked?(search_opts),
      do: fn -> impl().search(sparse, search_opts) end
  end

  # A hybrid leg carries no vectors: the fusion attaches them.
  defp hybrid_on_down(sparse, search_opts),
    do: on_down(sparse, Keyword.put(search_opts, :with_vector, false))

  # One event per keyword read, by the store `read/0` resolved to (a node
  # with the feed off reads sparse whatever `keyword_read` says): which
  # store serves, and the denominator for `keyword_fallback_total`.
  defp counted_read do
    store = read()
    :telemetry.execute([:engram, :search, :keyword_read], %{count: 1}, %{store: store})
    store
  end

  # The feed write runs whatever the sparse store returned (and only while
  # the feed is on); the first error wins.
  defp both(sparse, feed) do
    feed = if feed?(), do: feed.(), else: :ok
    if sparse == :ok, do: feed, else: sparse
  end

  defp str(nil), do: nil
  defp str(id), do: to_string(id)
end
