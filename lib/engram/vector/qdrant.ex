defmodule Engram.Vector.Qdrant do
  @moduledoc """
  Thin Req-based HTTP wrapper for the Qdrant REST API.
  All operations target a single collection.

  Config:
  - :qdrant_url — base URL (default http://localhost:6333)
  - QDRANT_API_KEY env var — API key for Qdrant Cloud (optional for local)
  - QDRANT_API_KEY_POINTS / QDRANT_API_KEY_MANAGE: optional keys per kind of
    call (`api_key/1`), each falling back to QDRANT_API_KEY

  Ops kill switches (env, read at boot in every environment; all default on;
  `false`/`0` to turn off, then restart):
  - QDRANT_RECONCILE_CONFIG: false = never PATCH the collection config (boot
    reconcile and the 60s poller's strict-mode sync).
  - QDRANT_RECONCILE_ON_DISK: false = skip only the on-disk group.
  - QDRANT_STRICT_MODE: false = the reconcile sets our two strict-mode
    guards (`max_disk_usage_percent`, `max_resident_memory_percent`) to 100
    and, on Qdrant Cloud, every hard limit we set (`QdrantLayout.desired_strict/1`,
    plus both byte breakers) to a ceiling no request reaches. `enabled` and
    Qdrant Cloud's own unindexed-filter guard are left as they are.
  - QDRANT_BACKPRESSURE_PREFLIGHT: false = EmbedNote never pauses for pressure.
  """

  alias Engram.Http.Retry
  alias Engram.Logger.Metadata
  alias Engram.Search.Fusion
  alias Engram.ServiceConfig
  alias Engram.Vector.DenseVectors
  alias Engram.Vector.FilterId
  alias Engram.Vector.PayloadKeys
  alias Engram.Vector.QdrantLayout

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  @default_url "http://localhost:6333"
  @default_collection "obsidian_notes"

  # The payload indexes (legacy and v5, by server version) are
  # `QdrantLayout.payload_indexes/2`.

  # The largest request shapes any caller sends, so the Qdrant Cloud strict
  # limits (`QdrantLayout.desired_strict/1`) can sit above them with headroom.
  # A caller with an unbounded input (a note's point ids, a tag list) chunks
  # or refuses to fit; test/engram/vector/qdrant_strict_callers_test.exs
  # pins both sides.
  @max_page 4096
  @max_ids 2048
  @max_write_batch 64

  # No @specs on these constant accessors: dialyzer's :underspecs flags
  # `pos_integer()` against the literal's success typing.

  @doc "Largest `limit` a scroll or query sends (OrphanSweep's id-only page)."
  def max_page, do: @max_page

  @doc "Largest id or value list in one `has_id` / `match.any` condition."
  def max_ids, do: @max_ids

  @doc """
  Most note ids one search filter carries on `n` (`build_tenant_filter/1`'s
  `:note_scope`): 5 `match.any` blocks of `max_ids/0`.
  """
  def max_note_ids, do: 5 * @max_ids

  @doc """
  Whether the collection has its `n` payload index (immutable chunk index,
  Engram#2263), cached per node for a minute. Strict mode answers 400 to a
  filter on an unindexed key, and the index is created by the first index
  pass per node (`ensure_collection/2`, which then marks it here), so a
  filtered search checks before it filters on `n`. Each pays at most one
  collection-info read a minute per collection.

  A failed read answers no but is not cached: a cached "no" would keep
  filtered searches on the slower tenant-only path for a minute.
  """
  @spec n_filterable?(String.t() | nil) :: boolean()
  def n_filterable?(col \\ nil) do
    col = col || collection()

    Engram.Cache.fetch(:note_id_filter, n_index_key(col), fn ->
      case n_index(col) do
        :present -> true
        :missing -> false
        :unknown -> Engram.Cache.no_store(false)
      end
    end)
  end

  @doc """
  The `n` index probe behind `n_filterable?/1`, uncached, telling an
  unreadable schema (`:unknown`: the read failed, or the answer holds no
  `payload_schema`) apart from an absent index (`:missing`). For
  `NotePayloadStamps`' done, which must never close on a guess.
  """
  @spec n_index(String.t() | nil) :: :present | :missing | :unknown
  def n_index(col \\ nil) do
    case collection_info(col || collection(), :search) do
      {:ok, %{"payload_schema" => %{} = schema}} ->
        if is_map_key(schema, PayloadKeys.short(:note)), do: :present, else: :missing

      _ ->
        :unknown
    end
  end

  defp n_index_key(col), do: {:n_index, base_url(), col}

  @keyword_probe_ms 60_000

  @doc """
  Whether the collection has its sparse `keyword` vector. False only once
  `drop_vector/4` removed it. Searches ask, so it never waits for
  Qdrant: it answers what this node last read (true before the first read)
  and, at most once a minute, has a background task read it again. Boot reads
  it too (`ensure_collection/2`).
  """
  @spec keyword_vector?(String.t() | nil) :: boolean()
  def keyword_vector?(col \\ nil) do
    col = col || collection()

    if ServiceConfig.get(:qdrant_keyword_probe, true) do
      {known, read_at} = last_vectors(col)

      _ =
        if read_at == nil or now_ms() - read_at >= @keyword_probe_ms,
          do: start_vector_probe(col)

      known.keyword
    else
      true
    end
  end

  @doc """
  The dense vectors the collection has, of those `QdrantLayout.dense_names/1`
  knows, or nil when no read has answered yet. The same memory as
  `keyword_vector?/1`. The first ask on a node waits for one read: after the
  16-bit vector is dropped a guess would write and search a vector that is
  gone. Later asks answer at once, and with `watch?` start a background read
  when the last one is a minute old.
  """
  @spec dense_vectors(String.t(), boolean()) :: [String.t()] | nil
  def dense_vectors(col, watch?) do
    if ServiceConfig.get(:qdrant_keyword_probe, true) do
      case last_vectors(col) do
        {known, nil} ->
          # Marked first, so callers behind this one do not queue up on a
          # server that does not answer.
          _ = put_vectors(col, known)
          read_vectors(col).dense

        {known, read_at} ->
          # With two known, one can be dropped at any time, whatever the flags.
          _ =
            if (watch? or not match?([_], known.dense)) and
                 now_ms() - read_at >= @keyword_probe_ms,
               do: start_vector_probe(col)

          known.dense
      end
    end
  end

  @doc "The dense vectors the collection has, read from the server now."
  @spec dense_vectors_stored(String.t()) :: {:ok, [String.t()]} | {:error, :collection_unreadable}
  def dense_vectors_stored(col) do
    with {:ok, info} <- readable_info(col),
         do: {:ok, put_vectors(col, vectors_of(info["config"]["params"])).dense}
  end

  # `BoundedTask`, not a bare `start_child`, which raises in the caller once
  # the task supervisor is gone: at shutdown Oban's jobs outlive it, and a
  # job would fail after paying for its embed. Not started = asked again in a
  # minute, on the last answer until then. One runs at a time in practice; a
  # task killed mid-run keeps its slot, hence a few.
  # Marked read before the task starts, so the next caller starts none.
  defp start_vector_probe(col) do
    _ = put_vectors(col, elem(last_vectors(col), 0))

    case Engram.BoundedTask.start(:qdrant_keyword_probe, 5, fn -> read_vectors(col) end) do
      :ok ->
        :ok

      :busy ->
        Logger.info(
          "qdrant keyword vector check not started",
          Metadata.with_category(:info, :search, reason: :busy)
        )
    end
  end

  @doc """
  Read now whether the collection has its `keyword` vector and remember it
  for `keyword_vector?/1`. A failed read keeps the last answer: after the
  drop, guessing "there" would send searches and writes to a vector Qdrant
  answers 400 for.
  """
  @spec probe_keyword_vector(String.t()) :: boolean()
  def probe_keyword_vector(col), do: read_vectors(col).keyword

  defp read_vectors(col) do
    case collection_info(col, :search) do
      {:ok, %{"config" => %{"params" => params}}} -> put_vectors(col, vectors_of(params))
      _ -> elem(last_vectors(col), 0)
    end
  end

  defp last_vectors(col) do
    case Engram.Cache.get(:qdrant_keyword_vector, {base_url(), col}) do
      {:ok, last} -> last
      :miss -> {%{keyword: true, dense: nil}, nil}
    end
  end

  defp put_vectors(col, known) do
    :ok = Engram.Cache.put(:qdrant_keyword_vector, {base_url(), col}, {known, now_ms()})
    known
  end

  # `params`: of a GET `result.config`, or a create body (the same two keys).
  defp vectors_of(params),
    do: %{keyword: has_vector?(params, "keyword"), dense: QdrantLayout.dense_names(params)}

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Sparse and dense vectors share one name space, and one delete.
  defp has_vector?(params, name),
    do:
      Enum.any?(["sparse_vectors", "vectors"], fn kind ->
        is_map(params[kind]) and is_map_key(params[kind], name)
      end)

  # Below 1.19.0 a restart after the drop could lose points still in the
  # write-ahead log (qdrant#9105).
  @min_drop_version "1.19.0"

  @doc """
  Delete a named vector from the collection and every point
  (`DELETE /collections/{col}/vectors/{name}`). IRREVERSIBLE: call it through
  `Engram.Vector.VectorDrop.delete/3`, which checks that nothing uses it.
  `:ok` when it is already gone.

  Refused on a server older than #{@min_drop_version} or of unknown version,
  while the collection is not green with its optimizer ok (a segment being
  optimized keeps its files until that ends), and with `prevent_unoptimized`
  on: until 1.20.4 that combination can block the server's consensus thread
  for good (qdrant#12140).

  `before_delete` gets the collection's info once every check has passed,
  right before the request, and anything but `:ok` from it stops the drop.

  When only the 4-bit vector will be left, the segment cap is lowered between
  the two (`QdrantLayout.segment_cap_change/2`). Before the delete, because the
  delete itself restarts Qdrant's optimizers, which plan merges at once by the
  cap they find: the 16-bit vector's would allow about 500k points a segment.
  After `{:error, {:segment_cap, reason}}` no delete was sent.
  """
  @spec drop_vector(
          String.t(),
          String.t(),
          Version.t() | nil,
          (map() -> :ok | {:error, term()})
        ) :: :ok | {:error, term()}
  def drop_vector(col, name, version, before_delete \\ fn _info -> :ok end) do
    with :ok <- droppable_version(version),
         {:ok, %{"config" => config} = info} <- readable_info(col) do
      cond do
        not has_vector?(config["params"], name) ->
          :ok

        get_in(config, ["optimizer_config", "prevent_unoptimized"]) ->
          {:error, :prevent_unoptimized}

        not match?(%{"status" => "green", "optimizer_status" => "ok"}, info) ->
          {:error, {:not_settled, info["status"], info["optimizer_status"]}}

        true ->
          left = List.delete(QdrantLayout.dense_names(config["params"]), name)

          with :ok <- before_delete.(info),
               :ok <- if(name == QdrantLayout.float16(), do: cap(col, config, left), else: :ok),
               do: delete_vector(col, name)
      end
    end
  end

  @doc """
  Gives the collection the segment cap that fits the dense vectors it has now
  (`QdrantLayout.segment_cap_change/2`). No PATCH when it has it.
  """
  @spec fit_segment_cap(String.t()) :: :ok | {:error, term()}
  def fit_segment_cap(col) do
    with {:ok, info} <- readable_info(col),
         do: cap(col, info["config"], QdrantLayout.dense_names(info["config"]["params"]))
  end

  # One try: the drop's job has 4 minutes, and the delete after this can take 2.
  defp cap(col, config, names) do
    with kb when is_integer(kb) <- QdrantLayout.segment_cap_change(config, names),
         body = %{"optimizers_config" => %{"max_segment_size" => kb}},
         {:error, reason} <- patch_collection(col, body, retry: false) do
      {:error, {:segment_cap, reason}}
    else
      _nothing_or_ok -> :ok
    end
  end

  @doc "`drop_vector/4` of the sparse `keyword` vector."
  @spec drop_keyword_vector(String.t()) :: :ok | {:error, term()}
  def drop_keyword_vector(col), do: drop_keyword_vector(col, server_version())

  @spec drop_keyword_vector(String.t(), Version.t() | nil) :: :ok | {:error, term()}
  def drop_keyword_vector(col, version), do: drop_vector(col, "keyword", version)

  @doc """
  Whether the collection holds the named vector, read from the server now
  (`keyword_vector?/1` answers from a cache, and guesses).
  """
  @spec vector_stored(String.t(), String.t()) ::
          {:ok, boolean()} | {:error, :collection_unreadable}
  def vector_stored(col, name) do
    with {:ok, info} <- readable_info(col),
         do: {:ok, has_vector?(info["config"]["params"], name)}
  end

  defp droppable_version(nil), do: {:error, {:qdrant_version, nil}}

  defp droppable_version(version) do
    if Version.compare(version, @min_drop_version) == :lt,
      do: {:error, {:qdrant_version, to_string(version)}},
      else: :ok
  end

  defp readable_info(col) do
    case collection_info(col) do
      {:ok, %{"config" => %{"params" => _}} = info} -> {:ok, info}
      _ -> {:error, :collection_unreadable}
    end
  end

  # Waits until every segment removed its files, so it gets its own timeouts:
  # without `timeout` a clustered Qdrant stops waiting after 10 s and answers
  # an error while it goes on. Sent once: the operator reads the collection
  # before asking again.
  defp delete_vector(col, name) do
    instrument(:delete_vector_name, fn ->
      with :ok <- vector_name_result(Req.delete(vector_url(col, name), vector_name_opts(110))) do
        {known, _} = last_vectors(col)

        _ =
          put_vectors(col, %{
            keyword: known.keyword and name != "keyword",
            dense: known.dense && List.delete(known.dense, name)
          })

        :ok
      end
    end)
  end

  defp vector_url(col, name), do: "#{base_url()}/collections/#{col}/vectors/#{name}"

  defp vector_name_opts(timeout_s) do
    Keyword.merge(req_opts(:indexing, :manage),
      params: [wait: true, timeout: timeout_s],
      receive_timeout: 120_000,
      retry: false
    )
  end

  defp vector_name_result({:ok, %{status: 200}}), do: :ok
  defp vector_name_result({:ok, %{status: status, body: body}}), do: {:error, {status, body}}
  defp vector_name_result({:error, reason}), do: {:error, reason}

  @doc """
  Add the 4-bit vector (`QdrantLayout.turbo4/0`) next to the 16-bit one, at its
  own size (`QdrantLayout.turbo4_dims/1`), empty on every point. `:ok` when it
  is there already. Refused below the first version proven with it, and while
  the disk has no room for the fill (`headroom/2`).

  Qdrant takes only size, distance and datatype here; on disk is a call of its
  own, before the fill (`put_on_disk/2`).
  """
  @spec add_turbo4_vector(String.t()) :: :ok | {:error, term()}
  def add_turbo4_vector(col) do
    version = server_version()

    with {:ok, info} <- readable_info(col) do
      vectors = info["config"]["params"]["vectors"] || %{}

      cond do
        is_map_key(vectors, QdrantLayout.turbo4()) ->
          :ok

        not QdrantLayout.turbo4?(version) ->
          {:error, {:qdrant_version, version && to_string(version)}}

        not is_map_key(vectors, QdrantLayout.float16()) ->
          {:error, :no_vector_to_copy}

        not headroom?(col) ->
          {:error, :no_disk_headroom}

        true ->
          create_turbo4_vector(col, vectors[QdrantLayout.float16()])
      end
    end
  end

  defp create_turbo4_vector(col, from) do
    name = QdrantLayout.turbo4()

    config = %{
      "size" => QdrantLayout.turbo4_dims(from["size"]),
      "distance" => from["distance"],
      "datatype" => "turbo4"
    }

    # Strict mode refuses (400) a create whose `timeout` is over `max_timeout`; it
    # never checks a delete's. Cut off early, the next run finds the vector.
    opts = [json: %{dense: config}] ++ vector_name_opts(QdrantLayout.max_timeout_s())

    instrument(:create_vector_name, fn ->
      with :ok <- vector_name_result(Req.put(vector_url(col, name), opts)) do
        {known, _} = last_vectors(col)
        _ = put_vectors(col, %{known | dense: [QdrantLayout.float16(), name]})
        :ok
      end
    end)
  end

  @doc """
  Move a dense vector's storage on disk, past the same headroom gate as the
  boot reconcile: Qdrant rewrites every segment for it. `:ok` when it is
  there already.
  """
  @spec put_on_disk(String.t(), String.t()) :: :ok | {:error, term()}
  def put_on_disk(col, name) do
    want = %{"vectors" => %{name => %{"on_disk" => true}}}

    with {:ok, info} <- readable_info(col) do
      cond do
        get_in(info, ["config", "params", "vectors", name, "on_disk"]) == true -> :ok
        gate_on_disk(col, want) == %{} -> {:error, :no_disk_headroom}
        true -> patch_collection(col, want)
      end
    end
  end

  @doc "Largest point batch one upsert or vector update sends."
  def max_write_batch, do: @max_write_batch

  @doc """
  The Qdrant base URL this node talks to (`:qdrant_url`), also the cache key
  for per-server values (ensure-collection memo, version, pressure, tenant
  IDF).
  """
  def base_url, do: ServiceConfig.get(:qdrant_url, @default_url)

  defp collection, do: ServiceConfig.get(:qdrant_collection, @default_collection)

  @doc "Returns the configured Qdrant collection name (env-var-driven)."
  def collection_name, do: collection()

  defp binary_quantization_enabled?,
    do: ServiceConfig.get(:qdrant_binary_quantization, true)

  # Wrap an HTTP call in a `:telemetry.span` so the PromEx Qdrant plugin
  # (engram-app/engram-infra#340) sees per-op latency + status. `op` is
  # a bounded atom (`:search`, `:upsert`, etc.); status is derived from
  # the result tuple. NEVER include collection name, point ids, or
  # user/vault context — cardinality contract.
  defp instrument(op, fun) when is_atom(op) and is_function(fun, 0) do
    :telemetry.span([:engram, :qdrant, :request], %{op: op}, fn ->
      result = fun.()
      _ = with {:error, reason} <- result, do: log_refused(op, refused_status(reason))
      {result, %{op: op, status: qdrant_status(result)}}
    end)
  end

  # 401 = the key is wrong, expired or missing; 403 = it lacks the right. Some
  # callers report a failure only as a skipped step, so every call says it
  # here. Never the body or the key.
  defp log_refused(what, status) when status in [401, 403] do
    Logger.error(
      "qdrant refused the API key: call=#{what} status=#{status}, check QDRANT_API_KEY, " <>
        "QDRANT_API_KEY_POINTS and QDRANT_API_KEY_MANAGE",
      Metadata.with_category(:error, :search)
    )
  end

  defp log_refused(_what, _status), do: :ok

  # Scroll and facet tag their errors with the call.
  defp refused_status({status, _body}), do: status
  defp refused_status({_tag, status, _body}), do: status
  defp refused_status(_reason), do: nil

  defp qdrant_status(:ok), do: :ok
  defp qdrant_status({:ok, _}), do: :ok
  defp qdrant_status({:error, _}), do: :error

  # Per-purpose Req options. `:indexing` (default) is patient — 30s timeout +
  # transient retries; callers are Oban workers where an in-call retry is
  # cheaper than burning a job attempt. `:search` backs the synchronous
  # `/api/search` request path and must fail fast: with the indexing opts a
  # Qdrant brownout pins each request up to ~2min (30s x 4 attempts), holding
  # Bandit processes and cascading into pool pressure. Same split the Voyage
  # embedder already has (`request_defaults(:query)` = 5s, one retry of a
  # connection that failed before any response).
  @doc false
  def req_opts(purpose \\ :indexing, role \\ :points)

  def req_opts(:search, role) do
    put_api_key(
      role,
      # Default 5s fail-fast; overridable per-process so a Bypass test can pin a
      # generous budget and not misread scheduler starvation as a real timeout.
      receive_timeout: ServiceConfig.get(:qdrant_search_timeout, 5_000),
      # One of two servers restarting closes every pooled connection to it. A
      # new connection reaches the other one through the load balancer.
      retry: &Retry.lost_connection/2,
      max_retries: 1,
      # A stopped host answers no SYN, and `receive_timeout` does not cover
      # the connect: without its own bound it waits Req's 30 s default.
      connect_options: [
        protocols: [:http1],
        timeout: div(ServiceConfig.get(:qdrant_search_timeout, 5_000), 2)
      ]
    )
  end

  def req_opts(:indexing, role) do
    {retry, max_retries} =
      case ServiceConfig.get(:qdrant_retry, :transient) do
        false -> {false, 0}
        mode -> {mode, 3}
      end

    put_api_key(
      role,
      receive_timeout: 30_000,
      retry: retry,
      max_retries: max_retries,
      retry_log_level: :warning,
      connect_options: [protocols: [:http1]]
    )
  end

  # Point writes wait until APPLIED (`wait=true`): an ack alone let a worker
  # stamp a note indexed while its points were still invisible to search.
  # `timeout` makes Qdrant give up before the client does (`req_opts/1`), so a
  # slow write ends as a server timeout, not a hang-up that leaves it running.
  defp write_opts(body, purpose \\ :indexing) do
    [json: Engram.Json.fragment(body), params: [wait: true, timeout: server_timeout_s(purpose)]] ++
      req_opts(purpose)
  end

  @doc """
  Qdrant-side `timeout` (whole seconds) for a request profile, below that
  profile's client `receive_timeout`. Floored at 1 (Qdrant reads 0 as no
  limit) and capped at `QdrantLayout.max_timeout_s/0`.
  """
  @spec server_timeout_s(:search | :indexing) :: pos_integer()
  # Clamped to the Cloud strict `max_timeout`: above it Qdrant 400s the
  # search outright. The client `receive_timeout` keeps the configured budget.
  def server_timeout_s(:search) do
    (div(ServiceConfig.get(:qdrant_search_timeout, 5_000), 1000) - 1)
    |> max(1)
    |> min(QdrantLayout.max_timeout_s())
  end

  # 5s under the 30s indexing `receive_timeout`.
  def server_timeout_s(:indexing), do: 25

  defp put_api_key(role, base) do
    case api_key(role) do
      nil -> base
      key -> Keyword.put(base, :headers, [{"api-key", key}])
    end
  end

  # Two roles, each falling back to the one QDRANT_API_KEY:
  #   :points: read the collection, read and write its points (a read-write
  #            key on this one collection is enough);
  #   :manage: create, delete or reconfigure the collection, its payload
  #            indexes and named vectors, and the server-wide /quotas,
  #            /metrics and /sys_metrics.
  # Qdrant lets a read-write key change payload indexes and named vectors too.
  # They are :manage here because only collection setup does that.
  defp api_key(:points), do: ServiceConfig.get(:qdrant_api_key_points) || shared_key()
  defp api_key(:manage), do: ServiceConfig.get(:qdrant_api_key_manage) || shared_key()

  defp shared_key, do: ServiceConfig.get(:qdrant_api_key)

  @doc """
  Whether this node may manage the collection. False only on a node given
  QDRANT_API_KEY_POINTS and neither QDRANT_API_KEY_MANAGE nor QDRANT_API_KEY
  (a web node in a split fleet). No key at all is a server without auth: true.
  """
  @spec manage?() :: boolean()
  def manage?, do: api_key(:manage) != nil or api_key(:points) == nil

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Ensure a collection exists with the given vector dimensions.
  Reads it first and creates it only when the server answers 404.

  Also creates the keyword/integer payload indexes every tenant-scoped filter
  depends on (#626, extended for OKF frontmatter fields). On an existing
  collection it creates only the ones its `payload_schema` lacks (#1609), so
  a field added to the list later reaches an already-deployed collection on
  the next boot instead of needing an out-of-band PUT.

  Cost: the `payload_schema` comes from the `collection_info` GET the shape
  check already makes, so a fully indexed collection adds no requests. The
  whole call is memoised per node (#1501), so this runs once per boot.
  """
  def ensure_collection(col \\ nil, dims) do
    col = col || collection()
    key = {base_url(), col, dims}

    # Memoised per node, per {url, collection, dims}. `Indexing.prepare_index/3`
    # calls this for EVERY note, and on an existing collection the answer cannot
    # change. Before the memo it was two round trips (a PUT that 409'd, then a
    # `collection_info` GET to verify shape). Measured in prod
    # 2026-08-28 — 853 `ensure_collection` and 853 `collection_info` calls
    # against 853 upserts, a 1:1:1 ratio, inside the slowest queue we have
    # (embed averages 738 ms). See #1501.
    #
    # Keyed on the resolved base URL, not just the collection name. That was
    # meant to keep the Bypass suites isolated — "each test's port is its own
    # key" — and it does not, which is why the memo is OFF under `:test` (see
    # `memo_enabled?/0`). A port is only unique while it is held: Bypass
    # releases it on test exit and the OS hands the same number to a later
    # `Bypass.open/0`, whose key then hits a marker the earlier test wrote.
    # `ensure_collection/2` returns `:ok` having issued no request at all, and
    # any test whose only HTTP comes from here dies in `Bypass`'s exit
    # verification with "No HTTP request arrived at Bypass" — far from the
    # cause, in a test that did nothing wrong. Measured directly: 8 requests on
    # a cold memo, 0 after reopening Bypass on the same port.
    #
    # A blanket `forget_collection_memo/0` in shared setup is NOT the fix. It
    # erases the whole namespace, so one async test would clear another's
    # marker mid-run and add unexpected requests — and `indexing_test.exs` and
    # `search_test.exs` both use `Bypass.expect_once`. That trades a
    # missing-request flake for a surplus-request one.
    #
    # ONLY success is memoised. A failure erases the entry so the next caller
    # retries — otherwise one transient Qdrant blip would be cached for the
    # life of the node and every subsequent index would fail against a
    # collection that was fine.
    # Deliberately NOT a read-through helper: that would cache whatever the
    # loader returns, so an error would be written and only then erased. In the
    # window between those two steps a concurrent caller reads the cached error
    # and fails WITHOUT attempting the network — turning one transient Qdrant
    # blip into several. Writing only on success closes that window rather than
    # cleaning up after it. Keys live under `{__MODULE__, key}`, which
    # `forget_collection_memo/0` erases.
    if memo_enabled?() do
      case :persistent_term.get({__MODULE__, key}, :__miss__) do
        :ok ->
          :ok

        :__miss__ ->
          case do_ensure_collection(col, dims) do
            {:ok, :verified} ->
              :persistent_term.put({__MODULE__, key}, :ok)
              :ok

            # Shape and indexes could not be read, so nothing is proven and
            # nothing is cached: the next caller checks again. Caching it would
            # strand a node without the payload indexes strict-mode filtering
            # needs until it restarts, which is the #1609 failure itself.
            {:ok, :unverified} ->
              :ok

            {:error, _} = error ->
              error
          end
      end
    else
      with {:ok, _} <- do_ensure_collection(col, dims), do: :ok
    end
  end

  # Defaults to on, so prod and dev keep #1501's saving; `config/test.exs`
  # turns it off. Switched rather than cleared because a switch cannot be
  # defeated by test ordering — there is no marker to leak in the first place,
  # so no async test can observe or erase another's. The one suite that exists
  # to test the memo turns it back on for itself.
  defp memo_enabled?, do: Application.get_env(:engram, :ensure_collection_memo, true)

  @doc """
  Drop the memoised "this collection is ready" marker for the current node.

  Needed if the collection is dropped or recreated out of band: without this
  the node keeps skipping `ensure_collection` and upserts fail against a
  collection that no longer exists. Not wired to anything automatic — a
  drop/recreate is a deliberate operator action, and this is the deliberate
  counterpart.
  """
  def forget_collection_memo do
    for {{__MODULE__, _} = k, _v} <- :persistent_term.get(), do: :persistent_term.erase(k)

    :ok
  end

  # Indexing needs the collection to be there, not the right to manage it. With
  # no manage key, or a refused one next to a points key of its own, check the
  # collection and go on. With one key for both, a refusal stays an error.
  defp do_ensure_collection(col, dims) do
    if manage?() do
      with {:error, {status, _}} = refused when status in [401, 403] <-
             ensure_managed(col, dims) do
        if api_key(:points) == api_key(:manage), do: refused, else: ensure_unmanaged(col)
      end
    else
      ensure_unmanaged(col)
    end
  end

  # Reads only, with the points key. A missing index is for a node with the
  # manage key to build: say so, and do not memoise, so this node looks again.
  defp ensure_unmanaged(col) do
    with {:ok, %MapSet{} = indexed} <- verify_collection_shape(col, collection_info(col)),
         version when version != :unknown <- layout_version(),
         [] <- missing_indexes(indexed, version) do
      _ = mark_n_filterable(col)
      {:ok, :verified}
    else
      {:error, _} = error ->
        error

      [_ | _] = missing ->
        Logger.warning(
          "qdrant payload indexes missing and no usable manage key on this node: " <>
            Enum.map_join(missing, ", ", &elem(&1, 0))
        )

        {:ok, :unverified}

      _unreadable ->
        {:ok, :unverified}
    end
  end

  # Read first, create only what is missing. A create needs a majority of a
  # cluster's servers even for a collection that is there: with one of two down
  # it fails, and the change it leaves queued can disturb later reads. A failed
  # read does not prove the collection is missing, so it is this call's error:
  # nothing is memoised, and the boot task and the index job try again.
  defp ensure_managed(col, dims) do
    case collection_info(col) do
      {:error, {404, _}} -> create_missing(col, dims, layout_version())
      # A 200 without a `result` still says it is there.
      {:error, {200, _}} = read -> ensure_existing(col, read, layout_version())
      {:error, _} = error -> error
      read -> ensure_existing(col, read, layout_version())
    end
  end

  # The app manages the layout but cannot read the server version: never
  # create a collection with a guessed (pre-1.19.2) layout, which on a 1.19.2
  # server would keep the wrong index params for good. The missing collection
  # is an error, retried on the next call.
  defp create_missing(_col, _dims, :unknown), do: {:error, :qdrant_version_unknown}

  defp create_missing(col, dims, version) do
    case create_collection(col, dims, version) do
      {:ok, :created} ->
        with :ok <- ensure_payload_indexes(col, MapSet.new(), version), do: reconciled(col)

      # Another node created it since the read.
      {:ok, :exists} ->
        ensure_existing(col, collection_info(col), version)

      {:error, _} = error ->
        error
    end
  end

  # `read`: a `collection_info/2` result for a collection the server says is
  # there. With an `:unknown` version its missing indexes get the old schemas.
  defp ensure_existing(col, read, :unknown), do: ensure_existing(col, read, nil)

  defp ensure_existing(col, read, version) do
    case verify_collection_shape(col, read) do
      {:ok, :unknown} ->
        {:ok, :unverified}

      {:ok, indexed} ->
        with :ok <- ensure_payload_indexes(col, indexed, version) do
          drop_retired_indexes(col, indexed)
          reconciled(col)
        end

      {:error, _} = error ->
        error
    end
  end

  # The server version the layout is chosen for (`QdrantLayout.tenant_layout?/1`).
  # Only while the app manages the layout (`:qdrant_reconcile_config`, the
  # same switch as the PATCH reconcile; off in tests, so Bypass suites see no
  # extra GET, and nil keeps the pre-1.19.2 layout). `:unknown` when managed
  # but unreadable.
  defp layout_version do
    if ServiceConfig.get(:qdrant_reconcile_config, true) do
      with nil <- server_version() do
        Logger.warning("qdrant version unreadable, no collection is created without it")
        :unknown
      end
    end
  end

  # Storage/safety params are best-effort: a failed reconcile is logged and
  # retried next boot, never a reason to stop indexing. Only the payload
  # indexes above gate `:verified`, because strict mode 400s without them.
  defp reconciled(col) do
    _ = reconcile_config(col)
    _ = mark_n_filterable(col)
    {:ok, :verified}
  end

  # Every payload index exists now, `n` included: say so to `n_filterable?/1`,
  # replacing a cached "no" from before the index was built (a reader that ran
  # first after boot), so a filtered search uses the `n` scope at once.
  # Behind the memo switch for the memo's reason: the key is the base URL, a
  # recycled Bypass port under test, so the marker would leak into unrelated
  # tests (and turn on a search's `n` scope against a fake with no `n`).
  defp mark_n_filterable(col) do
    if memo_enabled?(), do: Engram.Cache.put(:note_id_filter, n_index_key(col), true)
  end

  defp create_collection(col, dims, version) do
    body =
      dims
      |> QdrantLayout.create_params(version, ServiceConfig.get(:dense4_create, false))
      |> then(fn b ->
        if binary_quantization_enabled?() do
          Map.put(b, "quantization_config", %{"binary" => %{"always_ram" => true}})
        else
          b
        end
      end)

    opts = [json: Engram.Json.fragment(body)] ++ req_opts(:indexing, :manage)

    instrument(:ensure_collection, fn ->
      case Req.put("#{base_url()}/collections/#{col}", opts) do
        {:ok, %{status: status}} when status in [200, 201] ->
          _ = put_vectors(col, vectors_of(body))
          {:ok, :created}

        {:ok, %{status: 409}} ->
          {:ok, :exists}

        {:ok, %{status: status, body: body}} ->
          {:error, {status, body}}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  # Create a payload index for every filtered field the collection lacks.
  # `?wait=true` blocks until each index is ready so the next upsert or search
  # can't race an unbuilt one. Stops at the first failure so a real error
  # surfaces (and is not memoised). Keyword fields are equality/any-match
  # filters; integer fields (the OKF dates) are range filters.
  #
  # Runs on an EXISTING collection too, not just after a fresh create (#1609).
  # Create-only meant a field added to the list later never reached a
  # collection that already existed: prod indexed only the first four, and
  # strict mode 400'd every folder, tag, type and date filter.
  #
  # An index that exists is never re-created, so an existing collection keeps
  # its index params; only a missing field gets the version's schema.
  defp ensure_payload_indexes(col, indexed, version) do
    missing = missing_indexes(indexed, version)
    last = length(missing) - 1

    # Only the last create waits. Index ops apply in order on each shard, so
    # once the last is built every earlier one is too, and nine waited
    # fsync-bound builds in a row became one (the #2064 CI stall; verified on
    # 1.19.2 over 3000 points on 2 shards).
    missing
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {{field, schema}, i}, :ok ->
      case create_payload_index(col, field, schema, i == last) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp missing_indexes(indexed, version) do
    version
    |> QdrantLayout.payload_indexes(legacy_filter_fields?())
    |> Enum.reject(fn {field, _} -> MapSet.member?(indexed, field) end)
  end

  # R3b: drop the indexes an earlier release built and no reader filters on
  # any more (`PayloadKeys.retired_index_fields/0`), so they stop costing RAM
  # and disk on every point. Best-effort, like `reconcile_config/1`: a failed
  # drop is logged and retried on the next boot, never a reason to stop
  # indexing (no filter needs the index gone). Only after the desired creates,
  # and only fields the collection reports, so a collection without them gets
  # no request and a second boot sends none. Only the last drop waits, as
  # with the creates. A 404 (a peer node dropped it first) is done.
  @doc false
  # Public for the real-Qdrant test of that 404 (filter_roundtrip_test).
  def drop_retired_indexes(col, indexed) do
    retired = Enum.filter(PayloadKeys.retired_index_fields(), &MapSet.member?(indexed, &1))
    last = length(retired) - 1

    for {field, i} <- Enum.with_index(retired) do
      with {:error, reason} <- drop_payload_index(col, field, i == last) do
        Logger.warning(
          "qdrant_retired_index_drop_failed #{field}: #{Metadata.safe_reason(reason)}"
        )
      end
    end

    :ok
  end

  defp drop_payload_index(col, field, wait?) do
    path = "#{base_url()}/collections/#{col}/index/#{URI.encode(field, &URI.char_unreserved?/1)}"
    opts = [params: [wait: wait?]] ++ req_opts(:indexing, :manage)

    instrument(:delete_payload_index, fn ->
      case Req.delete(path, opts) do
        {:ok, %{status: status}} when status in [200, 404] -> :ok
        {:ok, %{status: status, body: body}} -> {:error, {status, body}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp create_payload_index(col, field, schema, wait?) do
    # A waited create blocks until the index is built over every existing
    # point, which on a large collection outlasts the default indexing
    # budget. A timeout here fails `ensure_collection` (deliberately not
    # memoised), so every retrying job would re-issue the same build. Give it
    # its own.
    opts =
      [
        json: %{field_name: field, field_schema: schema},
        params: [wait: wait?],
        receive_timeout: 120_000
      ] ++ req_opts(:indexing, :manage)

    instrument(:create_payload_index, fn ->
      case Req.put("#{base_url()}/collections/#{col}/index", opts) do
        {:ok, %{status: status}} when status in [200, 201] -> :ok
        {:ok, %{status: status, body: body}} -> {:error, {status, body}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # On an existing collection, confirm it has a named dense vector (16 or
  # 4-bit, `QdrantLayout.dense_names/1`) + the `keyword` sparse vector this
  # build requires. A legacy single-unnamed-vector
  # collection would otherwise 400 every upsert/search silently. Prod recreates
  # the collection through a rebuild; this guard catches a stale deploy. The
  # keyword vector may be gone (`drop_vector/4`) while the kwsearch
  # feed holds the keyword data; without the feed nothing else does.
  #
  # `read`: a `collection_info/2` result for `col`.
  defp verify_collection_shape(col, read) do
    case read do
      {:ok, %{"config" => %{"params" => params}} = info} ->
        known = put_vectors(col, vectors_of(params))

        if known.dense != [] and (known.keyword or Engram.KeywordStore.feed?()) do
          {:ok, indexed_fields(info)}
        else
          {:error, {:incompatible_collection_schema, col}}
        end

      # The points key is refused, or the collection is not there: every upsert
      # would fail the same way, after its embedding was paid for.
      {:error, {status, _}} = error when status in [401, 403, 404] ->
        error

      _ ->
        # Couldn't read collection info — don't block indexing on a transient
        # read error; the upsert will surface a real failure if shape is wrong.
        {:ok, :unknown}
    end
  end

  defp indexed_fields(info), do: MapSet.new(Map.keys(info["payload_schema"] || %{}))

  @doc """
  Delete a collection. Idempotent: returns `:ok` for both 200 and 404.
  """
  def delete_collection(col) do
    opts = req_opts(:indexing, :manage)

    instrument(:delete_collection, fn ->
      case Req.delete("#{base_url()}/collections/#{col}", opts) do
        {:ok, %{status: status}} when status in [200, 404] -> :ok
        {:ok, %{status: status, body: body}} -> {:error, {status, body}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Get collection info. Returns the raw `result` map from Qdrant
  (includes config, point count, etc.). `purpose` picks the Req opts
  (`:search` = 5s fail-fast, for pollers).
  """
  def collection_info(col, purpose \\ :indexing) do
    instrument(:collection_info, fn -> get_result("/collections/#{col}", purpose) end)
  end

  @doc """
  `GET /collections/{col}/memory` (Qdrant >= 1.18): disk/RAM/page-cache bytes
  per component. Older servers answer 404 -> `{:error, :unsupported}`.
  """
  def collection_memory(col) do
    instrument(:collection_memory, fn ->
      case get_result("/collections/#{col}/memory", :search) do
        {:error, {404, _}} -> {:error, :unsupported}
        other -> other
      end
    end)
  end

  @doc """
  `GET /collections/{col}/optimizations` (Qdrant >= 1.17): running and queued
  optimizations; `summary.queued_points` is the backlog the v5 pass gates on.
  Older servers answer 404 -> `{:error, :unsupported}`.
  """
  def optimizations(col) do
    instrument(:optimizations, fn ->
      case get_result("/collections/#{col}/optimizations", :search) do
        {:error, {404, _}} -> {:error, :unsupported}
        other -> other
      end
    end)
  end

  defp get_result(path, purpose, role \\ :points) do
    case Req.get(base_url() <> path, req_opts(purpose, role)) do
      {:ok, %{status: 200, body: %{"result" => result}}} -> {:ok, result}
      {:ok, %{status: status, body: body}} -> {:error, {status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Bring the collection's params to `QdrantLayout.desired/1`, PATCHing only
  what differs. Returns the PATCH keys applied (`[]` when already in shape, so
  a normal boot sends no PATCH).

  Four groups, each its own request so one refusal cannot block another, in
  this order:

    1. strict mode (version-gated in `QdrantLayout`), so the disk guard is
       live before anything rebuilds; on Qdrant 1.19+ with
       `QDRANT_MANAGE_QUOTAS=true`, the node-wide `PUT /quotas` too (reported
       as `"quotas"`), since 1.19 moved the disk guard there;
    2. optimizers, always (one optimization thread serialises the rebuild);
    3. on-disk (dense + sparse index), ONLY past `headroom/2`: Qdrant rewrites
       every segment for it, and no optimizer splits an existing segment, so
       the worst case is a rewrite of the whole collection at once.
  """
  def reconcile_config(col \\ nil) do
    if ServiceConfig.get(:qdrant_reconcile_config, true),
      do: do_reconcile_config(col || collection()),
      else: {:ok, []}
  end

  defp strict_mode?, do: ServiceConfig.get(:qdrant_strict_mode, true)

  @doc """
  `:cloud` for a Qdrant Cloud URL (`*.cloud.qdrant.io`, with or without a
  scheme), where the strict hard limits (`QdrantLayout.desired_strict/1`)
  apply; `:self_host` otherwise. `QDRANT_STRICT_PROFILE` (`:qdrant_strict_profile`)
  overrides it, so staging (self-host) can rehearse the Cloud limits.
  """
  @spec deployment(String.t()) :: :cloud | :self_host
  def deployment(url) do
    case ServiceConfig.get(:qdrant_strict_profile) do
      profile when profile in [:cloud, :self_host] -> profile
      _ -> deployment_by_host(url)
    end
  end

  @doc "`:override` when `:qdrant_strict_profile` decides `deployment/1`, `:host` otherwise."
  @spec deployment_source() :: :override | :host
  def deployment_source,
    do:
      if(ServiceConfig.get(:qdrant_strict_profile) in [:cloud, :self_host],
        do: :override,
        else: :host
      )

  # A scheme-less URL parses with no host; read it as `//host:port` then.
  defp deployment_by_host(url) do
    host = URI.parse(url).host || URI.parse("//" <> url).host || ""
    if String.ends_with?(host, ".cloud.qdrant.io"), do: :cloud, else: :self_host
  end

  # Boot only (this runs once per node), after the reconcile. A guard the
  # server does not enforce is not there, so say which, rather than imply a
  # write cap that is missing. `quotas` is this boot's `reconcile_quotas/2`
  # result: the `/quotas` guards count only when it succeeded (read back and
  # in shape, or PUT), so a refused PUT or an unreadable `/quotas` warns even
  # with QDRANT_MANAGE_QUOTAS=true. Unmanaged servers are not read (no extra
  # request) and warn. The app-side preflight still reads disk pressure.
  defp log_missing_guards(nil, _quotas), do: :ok

  defp log_missing_guards(version, quotas) do
    present = QdrantLayout.guard_kinds(version) ++ enforced_quota_kinds(version, quotas)

    for {kind, name} <- [disk: "disk", heap: "memory"], kind not in present do
      Logger.warning("qdrant #{name} write guard unavailable on #{version}")
    end

    :ok
  end

  defp enforced_quota_kinds(version, {:ok, _}), do: managed_quota_kinds(version)
  defp enforced_quota_kinds(_version, _error), do: []

  defp do_reconcile_config(col) do
    with {:ok, info} <- collection_info(col) do
      version = server_version()

      Logger.info("qdrant strict profile #{deployment(base_url())} (#{deployment_source()})")

      limits = strict_limits(col, volume_stats(), :fetch, info)

      diff =
        QdrantLayout.diff(
          info["config"] || %{},
          QdrantLayout.desired(
            version,
            limits,
            strict_mode?(),
            deployment(base_url()),
            tenant_graph?(info, version)
          )
        )

      {strict, rest} = Map.split(diff, ["strict_mode_config"])
      {on_disk, optimizers} = Map.split(rest, QdrantLayout.on_disk_keys())

      # Strict mode first, so the guards are live before anything rebuilds.
      strict_result = patch_collection(col, strict)
      quotas = reconcile_quotas(version, limits)

      results = [
        {strict, strict_result},
        quotas_group(quotas),
        {optimizers, patch_collection(col, optimizers)},
        on_disk_group(col, on_disk)
      ]

      applied = for {body, :ok} <- results, key <- Map.keys(body), do: key
      if applied != [], do: report_reconciled(applied)
      log_missing_guards(version, quotas)

      case for({_body, {:error, _} = e} <- results, do: e) do
        [] -> {:ok, applied}
        [error | _] -> error
      end
    end
    |> tap(&log_reconcile_failure/1)
  end

  # The per-tenant graph once no legacy `user_id` point is left
  # (`LEGACY_FILTER_FIELDS=false`); until then the global graph stays (one
  # user would otherwise be two disconnected subgraphs, legacy and v5).
  defp tenant_graph?(info, version) do
    switch? = not legacy_filter_fields?()
    graph? = QdrantLayout.tenant_graph?(info, version, switch?)

    if switch? and not graph? and QdrantLayout.tenant_layout?(version),
      do: Logger.warning("qdrant tenant graph skipped: the `u` index is not is_tenant")

    graph?
  end

  @doc """
  Strict-mode limits for `col` now (`QdrantLayout.strict_limits/2`): the
  volume from `/sys_metrics`, the collection's `/memory` disk_bytes and
  `QDRANT_MEMORY_LIMIT_BYTES`. Unknown sizes fall back to
  `QDRANT_STRICT_DISK_PERCENT` / `QDRANT_STRICT_MEMORY_PERCENT` (85).
  `memory`: a `collection_memory/1` result already in hand (the poller
  shares one per tick), or `:fetch`. `info`: the caller's GET
  `/collections/{name}` result (points and segment cap,
  `QdrantLayout.segment_points/1`); nil keeps the 0.35x disk reserve.
  """
  # No fetch for `info` here; every caller holds one or passes nil
  # (`read_pressure/2` fetches it on a cache miss, so the preflight never
  # runs off the 0.35x fallback while Qdrant answers).
  def strict_limits(col, volume, memory \\ :fetch, info \\ nil) do
    collection_bytes =
      case if(memory == :fetch, do: collection_memory(col), else: memory) do
        {:ok, %{"total" => %{"disk_bytes" => b}}} when is_integer(b) -> b
        _ -> nil
      end

    QdrantLayout.strict_limits(
      %{
        capacity: volume && volume.capacity,
        collection: collection_bytes,
        points: if(is_map(info), do: info["points_count"]),
        segment_points: QdrantLayout.segment_points(info),
        memory_limit: ServiceConfig.get(:qdrant_memory_limit_bytes)
      },
      %{
        memory_reserve: ServiceConfig.get(:qdrant_memory_reserve_bytes, 256 * 1024 * 1024),
        static: %{
          disk: ServiceConfig.get(:qdrant_strict_disk_percent, 85),
          heap: ServiceConfig.get(:qdrant_strict_memory_percent, 85)
        }
      }
    )
  end

  @doc """
  Keep the collection's strict-mode limits at `limits` (the poller, every
  tick), so they follow data growth and volume resizes without a deploy. On
  Qdrant 1.19+ with `QDRANT_MANAGE_QUOTAS=true`, `/quotas` is kept at the
  same limits. `version` is the caller's (cached) view, so mid-upgrade nodes
  may disagree; the two paths touch disjoint fields (the strict heap percent
  is the same on both), so they converge instead of fighting.
  PATCHes only when a percent moved (whole points, so >= 1), then logs and
  emits `[:engram, :qdrant, :strict_limits_changed]`.
  """
  def reconcile_strict_mode(col, info, limits, version \\ :fetch) do
    if ServiceConfig.get(:qdrant_reconcile_config, true),
      do: do_reconcile_strict_mode(col, info, limits, version),
      else: :ok
  end

  defp do_reconcile_strict_mode(col, info, limits, version) do
    version = if version == :fetch, do: server_version(), else: version
    strict = reconcile_strict_fields(col, info, limits, version)

    case reconcile_quotas(version, limits) do
      {:error, _} = error -> error
      _ -> strict
    end
  end

  defp reconcile_strict_fields(col, info, limits, version) do
    deployment = deployment(base_url())

    # Limits only: the unindexed-filter refusal is the boot reconcile's, set
    # after the payload indexes exist (this tick may run before them).
    want =
      version
      |> QdrantLayout.desired(limits, strict_mode?(), deployment)
      |> Map.take(["strict_mode_config"])
      |> Map.new(fn {key, strict} ->
        {key, Map.drop(strict, Map.keys(QdrantLayout.unindexed_refused(deployment)))}
      end)

    case QdrantLayout.diff(info["config"] || %{}, want) do
      diff when map_size(diff) == 0 ->
        :ok

      diff ->
        with :ok <- patch_collection(col, diff) do
          strict = diff["strict_mode_config"]

          Logger.info(
            "qdrant strict-mode limits changed: disk=#{inspect(strict["max_disk_usage_percent"])} " <>
              "memory=#{inspect(strict["max_resident_memory_percent"])}"
          )

          :telemetry.execute(
            [:engram, :qdrant, :strict_limits_changed],
            %{count: 1},
            %{disk: strict["max_disk_usage_percent"], heap: strict["max_resident_memory_percent"]}
          )
        end
    end
  end

  @doc """
  `GET /quotas` (Qdrant 1.19+): `{:ok, %{"config" => QuotaConfig, "usage" => ...}}`.
  Node-wide, not per collection.
  """
  def quotas, do: instrument(:quotas, fn -> get_result("/quotas", :search, :manage) end)

  # `/quotas` is node-wide: it caps every collection on the server, so it is
  # managed only with QDRANT_MANAGE_QUOTAS=true, on a server that holds this
  # app's collection alone (Qdrant Cloud prod). Shared servers (staging, a
  # self-host Qdrant used by other apps) keep the strict-mode heap guard and
  # the app-side preflight.
  defp managed_quota_kinds(version) do
    if ServiceConfig.get(:qdrant_manage_quotas, false),
      do: QdrantLayout.quota_kinds(version),
      else: []
  end

  # Keep `/quotas` at `limits` (Qdrant 1.19+). PUTs only on drift (PUT
  # replaces the whole config, so the body is all of it), and waits for
  # consensus so the next tick reads back what it wrote.
  # `{:ok, :changed | :unchanged}` or `{:error, _}`.
  defp reconcile_quotas(version, limits) do
    if managed_quota_kinds(version) == [] do
      {:ok, :unchanged}
    else
      want = QdrantLayout.desired_quotas(limits, strict_mode?())

      with {:ok, current} <- quotas() do
        if QdrantLayout.quotas_drift?(current["config"], want),
          do: put_quotas(want),
          else: {:ok, :unchanged}
      end
    end
  end

  defp put_quotas(want) do
    instrument(:update_quotas, fn ->
      case Req.put(
             base_url() <> "/quotas?wait=true",
             [json: want] ++ req_opts(:indexing, :manage)
           ) do
        {:ok, %{status: 200}} ->
          disk = want["max_disk_usage_percent"]
          heap = want["max_resident_memory_percent"]
          Logger.info("qdrant quota limits changed: disk=#{disk} memory=#{heap}")

          :telemetry.execute([:engram, :qdrant, :strict_limits_changed], %{count: 1}, %{
            disk: disk,
            heap: heap
          })

          {:ok, :changed}

        {:ok, %{status: status, body: body}} ->
          {:error, {status, body}}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp quotas_group({:ok, :changed}), do: {%{"quotas" => true}, :ok}
  defp quotas_group({:ok, :unchanged}), do: {%{}, :ok}
  defp quotas_group(error), do: {%{}, error}

  defp on_disk_group(col, on_disk) do
    body = gate_on_disk(col, on_disk)
    {body, patch_collection(col, body)}
  end

  defp log_reconcile_failure({:error, reason}),
    do: Logger.warning("qdrant config reconcile failed: #{Metadata.safe_reason(reason)}")

  defp log_reconcile_failure(_ok), do: :ok

  @self_host_on_disk_limit 1024 * 1024 * 1024

  # The on-disk group, or `%{}` when the headroom gate defers it. Only
  # evaluated when there is something to apply, so a steady-state boot makes
  # no /memory or /sys_metrics request.
  defp gate_on_disk(_col, on_disk) when map_size(on_disk) == 0, do: on_disk

  defp gate_on_disk(col, on_disk) do
    if ServiceConfig.get(:qdrant_reconcile_on_disk, true) do
      if headroom?(col), do: on_disk, else: %{}
    else
      Logger.info("qdrant_reconcile_deferred source=QDRANT_RECONCILE_ON_DISK")
      %{}
    end
  end

  defp headroom?(col) do
    collection_bytes =
      case collection_memory(col) do
        {:ok, %{"total" => %{"disk_bytes" => b}}} -> b
        _ -> nil
      end

    {decision, source, free} = headroom(collection_bytes, volume_stats())

    meta = %{decision: decision, source: source}
    measurements = %{free_bytes: free, collection_bytes: collection_bytes}

    Logger.info(
      "qdrant_reconcile_#{if decision == :apply, do: "on_disk_applied", else: "deferred"} " <>
        "source=#{source} free_bytes=#{inspect(free)} collection_bytes=#{inspect(collection_bytes)}"
    )

    :telemetry.execute([:engram, :qdrant, :headroom_gate], measurements, meta)
    decision == :apply
  end

  @doc """
  The on-disk headroom decision: `{:apply | :defer, source, free_bytes}`.

  The rewrite needs scratch space for the segment being rebuilt. On a prod
  clone (1.18.2, 447k points, 6 segments, one optimizer thread) it peaked at
  +0.26x the collection's `disk_bytes`. With volume stats (Qdrant Cloud
  `/sys_metrics`) it applies only when free disk is at least 0.5x the
  collection AND the projected peak, used + 0.35x (the measurement plus ~35%
  margin), stays under 80% of capacity, below strict mode's 85% write cap. Without them (self-host) it applies only to a
  collection under 1 GiB. An unknown collection size (no `/memory` before
  Qdrant 1.18) always defers.
  """
  def headroom(nil, volume), do: {:defer, :unknown_size, free_of(volume)}

  def headroom(size, nil) when size < @self_host_on_disk_limit, do: {:apply, :self_host_rule, nil}
  def headroom(_size, nil), do: {:defer, :self_host_rule, nil}

  # Integer form of `free >= 0.5 * size` and `(used + 0.35 * size) / cap < 0.8`.
  def headroom(size, %{used: used, capacity: cap} = volume) do
    free = free_of(volume)
    decision = if 2 * free >= size and 100 * used + 35 * size < 80 * cap, do: :apply, else: :defer
    {decision, :sys_metrics, free}
  end

  defp free_of(%{used: used, capacity: cap}), do: cap - used
  defp free_of(nil), do: nil

  # Qdrant Cloud exposes the volume's kubelet stats on `/sys_metrics`
  # (Prometheus text). Self-host has no such endpoint: nil.
  defp volume_stats do
    with text when is_binary(text) <- metrics_text("/sys_metrics"), do: parse_volume_stats(text)
  end

  # A Prometheus text page, or nil. Both pages need a key with global access,
  # so a node without one does not ask.
  defp metrics_text(path) do
    if manage?() do
      case Req.get(base_url() <> path, [decode_body: false] ++ req_opts(:search, :manage)) do
        {:ok, %{status: 200, body: text}} when is_binary(text) ->
          text

        {:ok, %{status: status}} ->
          _ = log_refused(path, status)
          nil

        _ ->
          nil
      end
    end
  end

  @doc false
  # `%{used:, capacity:}` from the `qdrant-storage-*` PVC's kubelet lines (the
  # pod also mounts other volumes, e.g. snapshots), or nil if either is absent.
  # A cluster lists one volume per server: the fullest, which refuses writes
  # first, over the smallest (they are the same size).
  def parse_volume_stats(text) do
    stats =
      for line <- String.split(text, "\n"),
          line =~ ~s(persistentvolumeclaim="qdrant-storage-),
          [name, value] <-
            [
              Regex.run(~r/^kubelet_volume_stats_(used|capacity)_bytes\{[^}]*\}\s+(\S+)/, line,
                capture: :all_but_first
              ) || []
            ],
          {num, _} <- [Float.parse(value)],
          do: {name, trunc(num)}

    case Enum.group_by(stats, &elem(&1, 0), &elem(&1, 1)) do
      %{"used" => used, "capacity" => capacity} ->
        %{used: Enum.max(used), capacity: Enum.min(capacity)}

      _ ->
        nil
    end
  end

  defp report_reconciled(changed) do
    Logger.info("qdrant config reconciled: #{Enum.join(changed, ", ")}")
    :telemetry.execute([:engram, :qdrant, :config_reconciled], %{count: 1}, %{changed: changed})
  end

  defp patch_collection(col, body, opts \\ [])
  defp patch_collection(_col, body, _opts) when map_size(body) == 0, do: :ok

  defp patch_collection(col, body, opts) do
    instrument(:update_collection, fn ->
      case Req.patch(
             "#{base_url()}/collections/#{col}",
             [json: Engram.Json.fragment(body)] ++
               Keyword.merge(req_opts(:indexing, :manage), opts)
           ) do
        {:ok, %{status: 200}} -> :ok
        {:ok, %{status: status, body: body}} -> {:error, {status, body}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  `GET /` -> the server's `Version`, or nil when unreadable: strict mode is
  then skipped (not guessed), and the next call tries again.
  """
  def server_version do
    with {:ok, %{status: 200, body: %{"version" => v}}} <-
           Req.get(base_url() <> "/", req_opts(:search)),
         {:ok, version} <- Version.parse(v) do
      version
    else
      _ -> nil
    end
  end

  @doc """
  `server_version/0`, node-cached for 10 minutes (it changes only on a Qdrant
  upgrade; nil is not cached, so an unreadable server is retried next call).
  """
  def cached_server_version,
    do: Engram.Cache.fetch(:qdrant_version, base_url(), &server_version/0)

  # Strict mode refusing a write for disk or memory (Qdrant >= 1.18.1):
  # `CollectionError::StrictMode` -> `StorageError::BadRequest`, HTTP 400,
  # message from `check_disk_usage` / the resident-memory check in
  # lib/collection/src/operations/verification/mod.rs. Searches and deletes
  # are never refused (delete ops are not "disk/memory-consuming"); deletes
  # map it anyway so a future Qdrant that does refuse them is handled alike.
  #
  # The capacity breakers are backpressure too (the byte sizes, and a
  # `max_points_count` set by hand; `check_collection_size_limit` in
  # verification/update.rs): a plain error makes EmbedNote retry, re-embedding (and re-paying Voyage) only to
  # be refused again; backpressure snoozes with the vectors retained.
  # Strings captured from 1.19.2 (qdrant_backpressure_test).
  @backpressure ~r/(Disk usage|Resident memory usage) is at \d+% of total|Max points count limit of \d+ reached|Max (vector|payload) storage size limit of [\d.]+MB reached/

  # A request-shape refusal (a limit, condition or filter over its strict
  # cap) is a code bug the same request repeats forever, so it is NOT
  # backpressure: it stays a plain error (attempts count, then the poison
  # park), logged and counted for the alert (review N1).
  @shape_refusal ~r/Limit exceeded \d+ > \d+ for |Condition size limit reached|Filter condition limit reached/

  # Qdrant 1.19+ node-wide quota (`/quotas`) refusing a write: HTTP 507, whose
  # only producer is StorageError::InsufficientStorage (src/actix/helpers.rs),
  # so the status alone is the signal, whatever the wording
  # (lib/shard/src/quota/check.rs). Point deletes are never refused; payload
  # key and vector deletes are (they rewrite the point).
  defp write_error(507, _body), do: {:error, :qdrant_backpressure}

  defp write_error(400, %{"status" => %{"error" => message}} = body) when is_binary(message) do
    cond do
      message =~ @backpressure ->
        {:error, :qdrant_backpressure}

      message =~ @shape_refusal ->
        Logger.error("qdrant strict-mode refused a request shape: #{message}")
        :telemetry.execute([:engram, :qdrant, :strict_shape_refusal], %{count: 1}, %{})
        {:error, {400, body}}

      true ->
        {:error, {400, body}}
    end
  end

  defp write_error(status, body), do: {:error, {status, body}}

  # A 200 is not always applied: with `wait=true`, a server `timeout` that
  # expires first answers 200 with `result.status = "wait_timeout"`
  # (`shard_ops.rs`). The op is queued and will apply, but its points may be
  # invisible now, which is the race `wait=true` exists to close, so it is an
  # error the caller must not stamp on. EmbedNote snoozes on it; the retry
  # reuses the retained vectors, so Voyage is not paid again.
  defp applied(%{"result" => %{"status" => "wait_timeout"}}), do: wait_timeout()

  defp applied(%{"result" => results}) when is_list(results) do
    if Enum.any?(results, &match?(%{"status" => "wait_timeout"}, &1)),
      do: wait_timeout(),
      else: :ok
  end

  defp applied(_body), do: :ok

  defp wait_timeout do
    :telemetry.execute([:engram, :qdrant, :wait_timeout], %{count: 1}, %{})
    {:error, :qdrant_wait_timeout}
  end

  @doc """
  How full Qdrant is, in whole percent, with the strict-mode limits it is
  measured against: `%{disk: pct | nil, heap: pct | nil, limits: limits}`.
  Disk is the storage volume from Qdrant Cloud `/sys_metrics`; heap is
  `memory_resident_bytes` from `/metrics` (the jemalloc figure strict mode
  checks) over `QDRANT_MEMORY_LIMIT_BYTES`. nil = unknown (self-host has no
  `/sys_metrics`; no limit configured), which callers treat as "not full".
  Node-cached for 60s, so the age of a reading is bounded by the TTL.
  """
  def pressure, do: Engram.Cache.fetch(:qdrant_pressure, base_url(), &read_pressure/0)

  @doc "Drop this node's cached `pressure/0` reading."
  def forget_pressure, do: Engram.Cache.evict_local(:qdrant_pressure, base_url())

  @doc """
  A fresh `pressure/0` reading (the poller), refreshing the cache. `memory`
  and `info`: a `collection_memory/1` / `collection_info/2` result to reuse,
  or `:fetch`; `info` nil = unknown (see `strict_limits/4`). A cache miss
  fetches both, so the preflight measures against the same segment-capped
  limit as the poller: without `info` the disk reserve is 0.35x the
  collection, which on prod 2026-12-06 put the preflight at 68% disk.
  """
  # ponytail: every node reads /sys_metrics, /metrics, /memory and the
  # collection once a minute. Cheap at a handful of nodes; share the
  # poller's reading over PubSub if the fleet grows.
  def read_pressure(memory \\ :fetch, info \\ :fetch) do
    volume = volume_stats()
    col = collection()

    reading = %{
      disk: disk_percent(volume),
      heap: heap_percent(),
      limits: strict_limits(col, volume, memory, pressure_info(col, info))
    }

    Engram.Cache.put(:qdrant_pressure, base_url(), reading)
    reading
  end

  defp pressure_info(col, :fetch) do
    case collection_info(col, :search) do
      {:ok, info} -> info
      _ -> nil
    end
  end

  defp pressure_info(_col, info), do: info

  @static_limits %{disk: %{percent: 85, reserve: nil}, heap: %{percent: 85, reserve: nil}}

  @doc """
  The worker response to `{:error, :qdrant_backpressure}`: an Oban snooze
  (no attempt consumed), jittered 31..90s so parked jobs do not return to a
  recovering Qdrant in one wave. Emits `[:engram, :qdrant, :backpressure]`.
  """
  def backpressure_snooze(reason) when reason in [:preflight, :refused] do
    :telemetry.execute([:engram, :qdrant, :backpressure], %{count: 1}, %{reason: reason})
    {:snooze, 30 + :rand.uniform(60)}
  end

  @doc """
  The Oban answer for a waited write that came back `:qdrant_wait_timeout`
  (queued, not applied): snooze without burning an attempt, so no worker
  reaches a final-attempt fallback (Repath's is a paid re-embed). Every
  write is idempotent, so the retry is safe. The event was already emitted
  by the write.
  """
  def wait_timeout_snooze, do: transient_snooze()

  @doc """
  The Oban answer for a Qdrant error worth waiting out
  (`transient_error?/1`): the same jittered 31..90s snooze, so an outage
  does not burn a worker's attempts.
  """
  def transient_snooze, do: {:snooze, 30 + :rand.uniform(60)}

  @doc "True for an error reason a later try can clear: a Qdrant 5xx, or no connection."
  @spec transient_error?(term()) :: boolean()
  def transient_error?({status, _body}) when is_integer(status), do: status >= 500
  def transient_error?(%Req.TransportError{}), do: true
  def transient_error?(_reason), do: false

  @doc """
  True when disk or heap is within `QDRANT_PREFLIGHT_MARGIN_POINTS` (default
  5) of its strict-mode limit, i.e. about to be refused. Unknown is never over.
  """
  def over_pressure?(%{disk: disk, heap: heap} = reading) do
    at_or_over?(disk, preflight_limit(reading, :disk)) or
      at_or_over?(heap, preflight_limit(reading, :heap))
  end

  @doc """
  The percent at which `over_pressure?/1` starts refusing `kind` (`:disk` |
  `:heap`) for `reading`: the live strict-mode limit less
  `QDRANT_PREFLIGHT_MARGIN_POINTS`. Maintenance gates (`Engram.Rebuild`)
  stop below it, so a user's write is never the first one held back.
  """
  def preflight_limit(reading, kind) do
    limits = Map.get(reading, :limits, @static_limits)
    limits[kind].percent - ServiceConfig.get(:qdrant_preflight_margin_points, 5)
  end

  defp at_or_over?(pct, limit), do: is_integer(pct) and pct >= limit

  defp disk_percent(%{used: used, capacity: cap}) when cap > 0, do: div(used * 100, cap)
  defp disk_percent(_), do: nil

  defp heap_percent do
    with limit when is_integer(limit) and limit > 0 <-
           ServiceConfig.get(:qdrant_memory_limit_bytes),
         text when is_binary(text) <- metrics_text("/metrics"),
         [_, value] <- Regex.run(~r/^memory_resident_bytes\s+(\S+)/m, text),
         {resident, _} <- Float.parse(value) do
      div(trunc(resident) * 100, limit)
    else
      _ -> nil
    end
  end

  @doc """
  Upsert a batch of points. Each point: `%{id, vector: %{name => v}, payload}`.
  A caller names its dense vector `"dense"`; it is stored under every dense
  vector the collection is written with (`DenseVectors.write_names/1`). The one
  place that decides it, so no write path can leave the 4-bit vector out or
  send it at the wrong size. Vectors may be packed (`unpack_point/1`).
  """
  def upsert_points(col \\ nil, points) do
    col = col || collection()

    with_names(col, &DenseVectors.write_names/1, &put_points(col, points, &1))
  end

  # `request` under the vector names `choose` gives. A vector dropped since this
  # node last read the collection makes the server refuse a request that names
  # it, whole (400): then it is sent once more under the names that are left. The
  # caller's own retry would cost an attempt, or a second paid embedding.
  defp with_names(col, choose, request) do
    with {:ok, names} <- choose.(col),
         {:error, {400, body}} = refused <- request.(names) do
      with true <- inspect(body) =~ "Not existing vector name",
           {:ok, _stored} <- dense_vectors_stored(col),
           {:ok, now} when now != names <- choose.(col) do
        request.(now)
      else
        _ -> refused
      end
    end
  end

  defp put_points(col, points, names) do
    serialized =
      Enum.map(points, fn p ->
        unpack_point(%{
          id: p.id,
          vector: DenseVectors.stored(p.vector, names),
          payload: p.payload
        })
      end)

    opts = write_opts(%{points: serialized})

    instrument(:upsert, fn ->
      case Req.put("#{base_url()}/collections/#{col}/points", opts) do
        {:ok, %{status: 200, body: body}} -> applied(body)
        {:ok, %{status: status, body: body}} -> write_error(status, body)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Replace the given named vectors on existing points; vectors not named and
  the payload are untouched. `points` are `%{id, vector: %{name => v}}`, the
  names as stored. Never creates a point: one that is gone answers 404, after
  part of the batch may have been applied. `only`: a filter Qdrant checks per
  point as it applies the write (`update_filter`), skipping the rest.
  """
  def update_vectors(col \\ nil, points, only \\ nil) do
    col = col || collection()
    serialized = Enum.map(points, fn p -> %{id: p.id, vector: p.vector} end)
    body = %{points: serialized}
    opts = write_opts(if only, do: Map.put(body, :update_filter, only), else: body)

    instrument(:update_vectors, fn ->
      case Req.put("#{base_url()}/collections/#{col}/points/vectors", opts) do
        {:ok, %{status: 200, body: body}} -> applied(body)
        {:ok, %{status: status, body: body}} -> write_error(status, body)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @payload_callers [:reconcile, :dek_rotation, :other]

  @doc "The values of the `caller` tag on `[:engram, :qdrant, :payload_write]`."
  def payload_callers, do: @payload_callers

  # Ids and (approximate, pre-JSON) size of every payload write: a PUT whose
  # latency grew with them went unseen until it hit p95 3 s. Counts only,
  # never ids or values (cardinality and privacy contract of `instrument/2`).
  # `caller` is the one fixed enum below, so the tag stays low-cardinality.
  defp payload_write(op, id_count, payload, opts) do
    caller = Keyword.get(opts, :caller, :other)
    caller = if caller in @payload_callers, do: caller, else: :other

    :telemetry.execute(
      [:engram, :qdrant, :payload_write],
      %{ids: id_count, bytes: :erlang.external_size(payload)},
      %{op: op, caller: caller}
    )
  end

  @doc """
  A different payload per point (`[{id, payload}]`), merged like
  a merge (keys it omits stay), in two requests whatever the count: one `/points/batch`
  of set_payload ops without `wait`, then one waited barrier. Qdrant runs a
  batch's ops one by one with the request's `wait` (`do_batch_update_points`),
  so a waited batch still pays a WAL flush per op. The barrier, a delete of a
  key no point has over the same ids, reaches every shard holding them after
  the batch (each shard applies its queue in order), so once it is applied
  the whole batch is too, and flushed. Verified on 1.19.2 with 3 shards.
  """
  # Never written, so the barrier delete changes nothing.
  @barrier_key "__engram_write_barrier"

  def set_payloads(col \\ nil, pairs), do: set_payloads(col, pairs, [])

  def set_payloads(_col, [], _opts), do: :ok

  # An entry is `{id, payload}` or `{id, payload, gone}`: `gone` are payload
  # keys to delete from that point in the same batch (`delete_payload`, the POST
  # route; never a PUT), for a shape that DROPS a key a merge would keep.
  def set_payloads(col, pairs, opts) when is_list(pairs) and is_list(opts) do
    col = col || collection()

    entries =
      Enum.map(pairs, fn
        {id, payload} -> {id, payload, []}
        full -> full
      end)

    payload_write(
      :set_payload,
      length(entries),
      Map.new(entries, &{elem(&1, 0), elem(&1, 1)}),
      opts
    )

    ops =
      Enum.flat_map(entries, fn {id, payload, gone} ->
        [
          {payload != %{}, %{set_payload: %{points: [id], payload: payload}}},
          {gone != [], %{delete_payload: %{points: [id], keys: gone}}}
        ]
        |> Enum.filter(&elem(&1, 0))
        |> Enum.map(&elem(&1, 1))
      end)

    batch = [json: Engram.Json.fragment(%{operations: ops}), params: [wait: false]] ++ req_opts()
    barrier = write_opts(%{keys: [@barrier_key], points: Enum.map(entries, &elem(&1, 0))})

    instrument(:set_payload, fn ->
      with :ok <-
             batch_accepted(Req.post("#{base_url()}/collections/#{col}/points/batch", batch)),
           :ok <- write(&Req.post/2, "/collections/#{col}/points/payload/delete", barrier) do
        verify_applied(col, entries)
      end
    end)
  end

  # Every op of the unwaited batch must be accepted ("acknowledged", or
  # "completed" if it applied first); anything else fails the page.
  defp batch_accepted({:ok, %{status: 200, body: %{"result" => results}}})
       when is_list(results) do
    case Enum.reject(
           results,
           &match?(%{"status" => s} when s in ["acknowledged", "completed"], &1)
         ) do
      [] -> :ok
      bad -> {:error, {:batch_op_failed, Enum.map(bad, & &1["status"])}}
    end
  end

  defp batch_accepted({:ok, %{status: status, body: body}}), do: write_error(status, body)
  defp batch_accepted({:error, reason}), do: {:error, reason}

  # The barrier proves the batch was applied in order and flushed, but not
  # that each op succeeded at apply time (a waited per-op write reported
  # that). So read the page back and compare: a payload that did not land
  # fails the page, and the caller retries it (re-review N4). One retrieve
  # of the set keys only, no vectors.
  defp verify_applied(col, entries) do
    want =
      Map.new(entries, fn {id, payload, _} ->
        {id, Engram.Json.decode!(Engram.Json.encode!(payload))}
      end)

    gone = Map.new(entries, fn {id, _, gone} -> {id, gone} end)

    keys =
      (Map.values(want) |> Enum.flat_map(&Map.keys/1)) ++ (Map.values(gone) |> List.flatten())

    opts =
      [json: %{ids: Map.keys(want), with_payload: Enum.uniq(keys), with_vector: false}] ++
        req_opts()

    case Req.post("#{base_url()}/collections/#{col}/points", opts) do
      {:ok, %{status: 200, body: %{"result" => points}}} when is_list(points) ->
        stored = Map.new(points, &{&1["id"], &1["payload"] || %{}})

        case for({id, _, _} <- entries, not landed?(stored[id], want[id], gone[id]), do: id) do
          [] -> :ok
          missing -> {:error, {:set_payloads_not_applied, missing}}
        end

      {:ok, %{status: status, body: body}} ->
        {:error, {status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp landed?(nil, _want, _gone), do: false

  defp landed?(stored, want, gone),
    do:
      Enum.all?(want, fn {k, v} -> stored[k] == v end) and
        Enum.all?(gone, &(not Map.has_key?(stored, &1)))

  defp write(request, path, opts) do
    case request.("#{base_url()}#{path}", opts) do
      {:ok, %{status: 200, body: body}} -> applied(body)
      {:ok, %{status: status, body: body}} -> write_error(status, body)
      {:error, reason} -> {:error, reason}
    end
  end

  # #590: note-metadata fields that leaked as plaintext into payloads written
  # before the fix. Canonical list — the mix task and prod rpc both go through
  # delete_leaked_plaintext_keys/1 so this never drifts.
  @leaked_plaintext_keys PayloadKeys.leaked_plaintext_keys()

  @doc """
  #590 backfill convenience: strip the known leaked plaintext keys
  (#{inspect(@leaked_plaintext_keys)}) from every existing point.

  Lives here (not in the Mix task) so it is callable from a release rpc,
  where `Mix` is not loaded:

      /app/bin/engram rpc 'Engram.Vector.Qdrant.delete_leaked_plaintext_keys() |> IO.inspect()'
  """
  def delete_leaked_plaintext_keys(col \\ nil),
    do: delete_payload_keys(col, @leaked_plaintext_keys)

  @doc """
  #590 backfill: delete the named payload keys from EVERY point in the
  collection (match-all filter). Vectors and all other payload keys are
  untouched — the cost-free way to strip leaked plaintext
  (`source_path`/`folder`/`tags`) from points written before the fix.
  Empty `keys` is a no-op.

  Kept on purpose after R3a stopped every per-edit payload write: an
  operator tool for one-off strips (`strip_qdrant_plaintext`), never on an
  edit path.
  """
  def delete_payload_keys(col \\ nil, keys)
  def delete_payload_keys(_col, []), do: :ok

  def delete_payload_keys(col, keys) when is_list(keys) do
    col = col || collection()
    opts = write_opts(%{keys: keys, filter: %{must: []}})

    instrument(:delete_payload, fn ->
      case Req.post("#{base_url()}/collections/#{col}/points/payload/delete", opts) do
        {:ok, %{status: 200, body: body}} -> applied(body)
        {:ok, %{status: status, body: body}} -> write_error(status, body)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  A point ready to send: each packed vector (a float32 binary, or a packed
  sparse `%{indices, values}`) as a pre-encoded JSON fragment. Unpacking to a
  float list and letting Jason walk it was the heap peak of indexing (~26 MB
  per 64-point batch). A vector that is not packed stays as it is.
  """
  def unpack_point(%{vector: %{} = named} = point),
    do: %{point | vector: Map.new(named, fn {name, v} -> {name, vector_json(v)} end)}

  def unpack_point(point), do: point

  # Formatted in Rust: no per-float term, each value its shortest f32 decimal.
  defp vector_json(dense) when is_binary(dense),
    do: Jason.Fragment.new(Engram.Native.dense_json(dense))

  defp vector_json(%{indices: indices, values: values}) when is_binary(indices),
    do: Jason.Fragment.new(Engram.Native.sparse_json(indices, values))

  defp vector_json(plain), do: plain

  @doc """
  Delete the listed point ids outright. Empty list is a no-op.

  The identity-safe delete: point ids come from `chunks.qdrant_point_id`, so
  this reaches a note's points even when one predates `n`, which
  `delete_by_note/4` cannot match. Callers use both.
  """
  def delete_points(col \\ nil, point_ids)
  def delete_points(_col, []), do: :ok

  def delete_points(col, point_ids) when is_list(point_ids) do
    col = col || collection()
    opts = write_opts(%{points: point_ids})

    instrument(:delete, fn ->
      case Req.post("#{base_url()}/collections/#{col}/points/delete", opts) do
        # 404 is a missing COLLECTION, so there is nothing to delete. Missing
        # point ids come back 200. Treating it as an error made DeleteNoteIndex
        # (#1608, which retries now rather than swallowing) burn its attempts
        # on a stack that has never indexed anything.
        {:ok, %{status: 200, body: body}} -> applied(body)
        {:ok, %{status: 404}} -> :ok
        {:ok, %{status: status, body: body}} -> write_error(status, body)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Delete all points of one note in a user+vault, by its id `n` (see
  `note_filter/4`).
  """
  def delete_by_note(col \\ nil, user_id, vault_id, note_id),
    do: delete_by_note_except(col, user_id, vault_id, note_id, [])

  @doc """
  `delete_by_note/4`, keeping the points in `keep_ids`.
  """
  def delete_by_note_except(col, user_id, vault_id, note_id, keep_ids) do
    filter = note_filter(user_id, vault_id, note_id)

    filter =
      if keep_ids == [], do: filter, else: Map.put(filter, :must_not, [%{has_id: keep_ids}])

    delete_matching(col, filter)
  end

  @doc """
  Delete every point `filter` matches, checked by the server as it deletes. An
  empty filter matches the whole collection. `purpose` picks the `req_opts/1`
  profile.
  """
  @spec delete_matching(String.t() | nil, map(), :search | :indexing) :: :ok | {:error, term()}
  def delete_matching(col, filter, purpose \\ :indexing) do
    col = col || collection()
    opts = write_opts(%{filter: filter}, purpose)

    instrument(:delete, fn ->
      case Req.post("#{base_url()}/collections/#{col}/points/delete", opts) do
        # Missing collection: nothing to delete. See `delete_points/2`.
        {:ok, %{status: 200, body: body}} -> applied(body)
        {:ok, %{status: 404}} -> :ok
        {:ok, %{status: status, body: body}} -> write_error(status, body)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc "Exact count of the points matching `filter` (`{:ok, n}`)."
  @spec count(String.t() | nil, map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def count(col, filter) do
    col = col || collection()
    opts = [json: %{filter: filter, exact: true}] ++ req_opts()

    instrument(:count, fn ->
      case Req.post("#{base_url()}/collections/#{col}/points/count", opts) do
        {:ok, %{status: 200, body: %{"result" => %{"count" => count}}}} -> {:ok, count}
        {:ok, %{status: status, body: body}} -> {:error, {status, body}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Delete every point owned by `user_id` across all of their vaults. Used by
  the inactivity soft-delete, `Engram.Workers.PurgeUserVectors` (after a hard
  delete) and OrphanSweep — single Qdrant call regardless of vault count.
  `purpose` picks the `req_opts/1` profile; all three are background work.
  """
  def delete_by_user(col \\ nil, user_id, purpose \\ :indexing),
    do: delete_matching(col, %{must: [match_filter(:user, user_id)]}, purpose)

  @doc """
  Delete all points for a given user+vault combination (vault-level cleanup).
  """
  def delete_by_vault(col \\ nil, user_id, vault_id) do
    delete_matching(col, %{must: [match_filter(:user, user_id), match_filter(:vault, vault_id)]})
  end

  @doc """
  T3.7 — scrolls all points matching a filter, paginated. Used by the
  DEK-rotation orchestrator to re-encrypt every point in a user's tenant
  without touching vectors.

  Options:
    * `:filter` — a Qdrant filter map, e.g. `%{must: [%{key: "user_id", match: %{value: 42}}]}`
    * `:limit` — page size (default 200)
    * `:offset` — opaque page-token returned from a prior call's `next_page_offset` (nil on first call)
    * `:with_payload` — a list of the keys the caller reads, or `false`
      (default). Never `true` (Task 15.7).
    * `:with_vector` — defaults to `false`

  Returns `{:ok, %{points: [...], next_page_offset: term() | nil}} | {:error, term()}`.
  """
  def scroll(col \\ nil, opts) when is_list(opts) do
    collection_name = col || collection()
    url = "#{base_url()}/collections/#{collection_name}/points/scroll"
    limit = Keyword.get(opts, :limit, 200)

    # Above max_page/0 the Cloud strict limit refuses the page; fail here,
    # where the bad caller is in the stacktrace.
    if limit > @max_page,
      do: raise(ArgumentError, "scroll limit #{limit} is over max_page #{@max_page}")

    body = %{
      filter: Keyword.fetch!(opts, :filter),
      with_payload: Keyword.get(opts, :with_payload, false),
      with_vector: Keyword.get(opts, :with_vector, false),
      limit: limit
    }

    body =
      case Keyword.get(opts, :offset) do
        nil -> body
        offset -> Map.put(body, :offset, offset)
      end

    instrument(:scroll, fn ->
      case Req.post(url, [json: Engram.Json.fragment(body)] ++ req_opts()) do
        {:ok,
         %Req.Response{
           status: 200,
           body: %{"result" => %{"points" => points, "next_page_offset" => next}}
         }} ->
          {:ok, %{points: points, next_page_offset: next}}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:qdrant_scroll, status, body}}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc """
  Every distinct value of the indexed payload `key` that some point still
  holds (count above 0), read from its index
  (`POST /collections/{col}/facet`, Qdrant >= 1.12; a uuid index answers
  dashed). No point payload is read. `exact: true` because the approximate
  facet samples once a segment holds many values and can miss rare ones.

  Facet has no offset, so a full page (`max_page/0`, under the strict
  `max_query_limit`) repeats with every value seen so far excluded, in
  `max_ids/0` chunks (the strict `condition_max_size`), until a short page.
  https://api.qdrant.tech/api-reference/points/facet
  """
  @spec facet_values(String.t() | nil, String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def facet_values(col \\ nil, key), do: facet_page(col || collection(), key, [])

  # ponytail: one must_not condition per max_ids chunk, so the strict
  # filter_max_conditions (64) caps this near 64 * max_ids (~131k values).
  # Past that, page on a second indexed key.
  defp facet_page(col, key, seen) do
    body = %{key: key, limit: @max_page, exact: true}

    body =
      if seen == [],
        do: body,
        else:
          Map.put(body, :filter, %{
            must_not:
              for(ids <- Enum.chunk_every(seen, @max_ids), do: %{key: key, match: match(ids)})
          })

    opts =
      [json: Engram.Json.fragment(body), params: [timeout: server_timeout_s(:indexing)]] ++
        req_opts()

    result =
      instrument(:facet, fn ->
        case Req.post("#{base_url()}/collections/#{col}/facet", opts) do
          {:ok, %{status: 200, body: %{"result" => %{"hits" => hits}}}} ->
            {:ok, hits}

          {:ok, %{status: status, body: body}} ->
            {:error, {:qdrant_facet, status, body}}

          {:error, reason} ->
            {:error, reason}
        end
      end)

    # The exact facet counts visible points only, so an index entry left by
    # deleted points answers count 0: no value of the key, dropped. Hits come
    # count-descending, so after a 0 every value is 0 and the walk is done;
    # a 0 never reaches the next page's exclusion list (or the strict
    # condition cap).
    with {:ok, hits} <- result do
      {live, dead} = Enum.split_with(hits, &(is_integer(&1["count"]) and &1["count"] > 0))
      seen = seen ++ Enum.map(live, & &1["value"])

      if length(hits) < @max_page or dead != [],
        do: {:ok, seen},
        else: facet_page(col, key, seen)
    end
  end

  @doc """
  Vector similarity search. Returns list of result structs with score + payload.

  Options:
  - `:user_id`     — filter to this user's points (required for tenant isolation)
  - `:vault_id`    — filter to a specific vault (omit for cross-vault search)
  - `:limit`       — number of results (default 5)
  - `:folder_hmac` — filter to points whose folder_hmac equals this value
                     (Phase B.2.3 — base64-encoded HMAC, no plaintext folder)
  - `:tags_hmac`   — filter to points with ANY of these tag HMACs
                     (Phase B.2.3 — base64-encoded list, no plaintext tags)

  For a background compare (`Engram.Search.Dense4Shadow`):
  - `:using`: the dense vector to search, whatever `dense4_read` says
  - `:exact`: compare every vector: no graph, no quantization
  - `:point_ids`: only these points, on top of the filter
  - `:exclude_point_ids`: never these points
  - `:timeout_ms`: a shorter client timeout; the server's is 1 s under it
  - `:op`: the request metric's `op` (default `:search`)
  """
  def search(col \\ nil, vector, search_opts) do
    col = col || collection()

    search_opts = using_dense(col, search_opts)

    instrument(Keyword.get(search_opts, :op, :search), fn ->
      do_search(col, search_req(search_body(vector, search_opts), search_opts))
    end)
  end

  @doc """
  Up to `n` of the user's points, picked at random by the server, each with
  its stored `dense` vector as `:vector`. A point without one is never picked.
  For a background compare: `search/3`'s `:timeout_ms` and that compare's op.
  """
  @spec random_points(String.t(), Ecto.UUID.t(), pos_integer(), pos_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def random_points(col, user_id, n, timeout_ms) do
    dense = QdrantLayout.float16()
    %{must: tenant} = build_tenant_filter(user_id: user_id)

    body = %{
      query: %{sample: "random"},
      filter: %{must: tenant ++ [%{has_vector: dense}]},
      limit: n,
      with_payload: false,
      with_vector: [dense]
    }

    instrument(:shadow_search, fn ->
      do_search(col, search_req(body, timeout_ms: timeout_ms))
    end)
  end

  defp search_req(body, search_opts) do
    opts = [json: Engram.Json.fragment(body)] ++ req_opts(:search)

    case search_opts[:timeout_ms] do
      nil -> opts
      ms -> Keyword.merge(opts, receive_timeout: ms, server_timeout_s: max(div(ms, 1000) - 1, 1))
    end
  end

  # The dense vector this search reads (`:using`), decided once per request:
  # its params, and the vectors MMR gets, belong to that one.
  defp using_dense(col, search_opts),
    do: Keyword.put_new_lazy(search_opts, :using, fn -> DenseVectors.read_name(col) end)

  defp using(search_opts), do: Keyword.get(search_opts, :using, QdrantLayout.float16())

  @doc false
  def search_body(vector, search_opts) do
    base = %{
      query: DenseVectors.fit(vector, using(search_opts)),
      using: using(search_opts),
      filter:
        search_opts
        |> build_tenant_filter()
        |> only_points(search_opts[:point_ids])
        |> without_points(search_opts[:exclude_point_ids]),
      limit: Keyword.get(search_opts, :limit, 5),
      with_payload: false
    }

    case quantization_params(search_opts) do
      nil -> base
      params -> Map.put(base, :params, params)
    end
    |> maybe_with_vector(search_opts)
  end

  defp only_points(filter, nil), do: filter
  defp only_points(filter, ids), do: Map.update!(filter, :must, &(&1 ++ [%{has_id: ids}]))

  # A top-level `must_not`. The note scope puts its own inside its per-point
  # `should`, never at the top.
  defp without_points(filter, nil), do: filter
  defp without_points(filter, ids), do: Map.put(filter, :must_not, has_ids(ids))

  # MMR's vectors ride on the pool query itself (one call), and only when
  # MMR runs (`:with_vector`, set by `Engram.Search` at diversity > 0).
  defp maybe_with_vector(body, search_opts) do
    if Keyword.get(search_opts, :with_vector, false),
      do: Map.put(body, :with_vector, [using(search_opts)]),
      else: body
  end

  # Per-query quantization params. full_precision bypasses binary quant
  # (exact-cosine traversal over full floats); otherwise the binary funnel. The
  # 4-bit vector gets a wider search, both parts tunable (`DenseVectors`).
  defp quantization_params(search_opts) do
    if Keyword.get(search_opts, :exact, false),
      do: %{exact: true, quantization: %{ignore: true}},
      else: approximate_params(search_opts)
  end

  defp approximate_params(search_opts) do
    turbo4? = using(search_opts) == QdrantLayout.turbo4()

    quantization =
      cond do
        Keyword.get(search_opts, :full_precision, false) ->
          %{ignore: true}

        binary_quantization_enabled?() ->
          %{rescore: true, oversampling: if(turbo4?, do: DenseVectors.oversampling(), else: 3.0)}

        true ->
          nil
      end

    params = if quantization, do: %{quantization: quantization}
    if turbo4?, do: Map.put(params || %{}, :hnsw_ef, DenseVectors.hnsw_ef()), else: params
  end

  # -- Dual-format filters (Task 15.4) -----------------------------------
  #
  # A collection that predates the v5 layout holds v3/v4 points (long
  # `*_hmac` keys, base64 HMACs, dashed uuids) next to v5 points (short
  # `PayloadKeys` keys, 128-bit hex ids). The tenant conditions go
  # through `match_filter/2`: it matches EITHER format with a
  # `should` while `:legacy_filter_fields` is on (the default: a self-host
  # collection keeps its v3/v4 points until each note is rewritten), and only
  # the v5 format once no legacy point is left (prod, after the v5 pass). A
  # `should` nested in a `must` is still an AND with the other conditions, so
  # tenant scoping is unchanged.

  @type match_field :: :user | :vault
  @type key_condition :: %{key: String.t(), match: map()}

  @legacy_keys %{user: "user_id", vault: "vault_id"}
  @v5_keys %{user: :user_id, vault: :vault_id}

  @doc """
  Whether filters still match the legacy (v3/v4) keys
  (`LEGACY_FILTER_FIELDS`, default on): the collection may hold legacy-format
  points. Only these points carry ciphertext; a v5 payload has none
  (`Engram.Indexing.identity_payload/1`).
  """
  @spec legacy_filter_fields?() :: boolean()
  def legacy_filter_fields?, do: ServiceConfig.get(:legacy_filter_fields, true)

  @doc """
  The legacy-key condition alone, for a caller that must touch only
  legacy-format points (the DEK sweep). Use only while `legacy_filter_fields?/0`:
  the v3 cluster has no index on these keys, and strict mode 400s.
  """
  @spec legacy_match_filter(match_field(), term()) :: key_condition()
  def legacy_match_filter(field, value),
    do: %{key: Map.fetch!(@legacy_keys, field), match: match(value)}

  @doc """
  One filter condition for `field` equal to `value` (a list matches any), in
  both payload formats while legacy filters are on, v5 only once they are off
  (the v3 cluster has no index for a legacy key). Takes ids as stored in
  Postgres. Every other filter resolves in Postgres to note ids
  (`build_tenant_filter/1`, `:note_scope`).
  """
  @spec match_filter(match_field(), term()) :: key_condition() | %{should: [key_condition()]}
  def match_filter(field, value) do
    v5 = %{key: PayloadKeys.short(Map.fetch!(@v5_keys, field)), match: match(v5_value(value))}

    if legacy_filter_fields?(),
      do: %{should: [legacy_match_filter(field, value), v5]},
      else: v5
  end

  defp match(values) when is_list(values), do: %{any: values}
  defp match(value), do: %{value: value}

  defp v5_value(ids) when is_list(ids), do: Enum.map(ids, &FilterId.uuid(to_string(&1)))
  defp v5_value(id), do: FilterId.uuid(to_string(id))

  defp v5_eq(name, value), do: %{key: PayloadKeys.short(name), match: %{value: value}}

  # One note's points, by its id `n` (R3b). Every point carries `n`: the
  # writer has stamped it since R2, the prod backfill ledger is closed, and a
  # self-host point the backfill has not reached yet is still removed by id
  # (`delete_points/2`, the primary delete) and else by OrphanSweep. The
  # `p`/`path_hmac` arm is gone with its retired indexes.
  defp note_filter(user_id, vault_id, note_id) do
    tenant = [match_filter(:user, user_id), match_filter(:vault, vault_id)]
    %{must: tenant ++ [v5_eq(:note, FilterId.uuid(to_string(note_id)))]}
  end

  @doc false
  # Public for filter-shape tests only (test/engram/vector/qdrant_filter_test.exs).
  # Extracted from search/3 so all three query shapes share the tenant and
  # the note scope. R3a: no payload filter key beyond the identity ones.
  def build_tenant_filter(search_opts) do
    user_id = Keyword.fetch!(search_opts, :user_id)
    vault_id = Keyword.get(search_opts, :vault_id)

    tenant = [match_filter(:user, user_id)]
    # `vault_id` accepts one id or a set. The set form is what a multi-vault
    # OAuth grant (and a subset-restricted API key) needs: without it the only
    # options were one query per vault or dropping the filter entirely, and
    # dropping it leaks every vault the credential was scoped away from (#729).
    tenant = if vault_id, do: tenant ++ [match_filter(:vault, vault_id)], else: tenant

    note_scope(tenant, Keyword.get(search_opts, :note_scope))
  end

  # `:note_scope`, the Postgres resolver's answer (`Engram.Search`). A point
  # with `n` is matched by its note id; a point without `n` (not yet
  # backfilled, or written by a release before R2) passes as `is_empty(n)`
  # (or by `must_not` missing it) and `Engram.Search` drops it in Postgres
  # unless its note is in scope, so it stays findable during the backfill and
  # is never a wrong hit. After the backfill no point is empty, so the branch
  # costs one index probe. Kept for a self-host that skips releases: its
  # points without `n` stay findable until its backfill reaches them. The
  # tenant (`u`, `v`) holds for every point. An empty complement matches the
  # whole tenant. Past `max_note_ids/0` the filter would break the strict
  # condition limits, so it raises: the resolver caps below it. The exclusion
  # is nested in `must`, so a caller's own top-level `must_not` (recommend's
  # source points) stays its own.
  defp note_scope(tenant, nil), do: %{must: tenant}
  defp note_scope(tenant, {:exclude, []}), do: %{must: tenant}

  defp note_scope(tenant, {kind, ids}) do
    if length(ids) > max_note_ids(),
      do: raise(ArgumentError, "note_scope: #{length(ids)} ids > #{max_note_ids()}")

    case kind do
      :ids -> %{must: tenant ++ [%{should: n_blocks(ids) ++ [n_empty()]}]}
      :exclude -> %{must: tenant ++ [%{must_not: n_blocks(ids)}]}
    end
  end

  defp n_empty, do: %{is_empty: %{key: PayloadKeys.short(:note)}}

  # No ids stays one condition that matches nothing: an empty `should`
  # matches everything.
  defp n_blocks([]), do: [n_any([])]
  defp n_blocks(ids), do: id_blocks(ids, &n_any/1)

  defp n_any(ids),
    do: %{
      key: PayloadKeys.short(:note),
      match: %{any: Enum.map(ids, &FilterId.uuid(to_string(&1)))}
    }

  @doc """
  Keyword-only search against the sparse `keyword` vector. `sparse` is
  `%{indices: [u32], values: [float]}`. Same options as `search/3`.
  """
  def sparse_search(col \\ nil, sparse, search_opts) do
    col = col || collection()

    search_opts = using_dense(col, search_opts)

    instrument(:sparse_search, fn ->
      do_search(col, search_req(sparse_search_body(sparse, search_opts), search_opts))
    end)
  end

  @doc false
  def sparse_search_body(sparse, search_opts) do
    %{
      query: %{indices: sparse.indices, values: sparse.values},
      using: "keyword",
      filter: build_tenant_filter(search_opts),
      limit: Keyword.get(search_opts, :limit, 5),
      with_payload: false
    }
    |> maybe_tenant_idf(search_opts)
    |> maybe_with_vector(search_opts)
  end

  # `tenant_idf: true` (Qdrant >= 1.19.0, see `Engram.Search.tenant_idf?/1`)
  # computes the keyword leg's IDF over the user's own points instead of the
  # whole shard. Sparse dims are already HMAC-keyed per user, so a term's
  # document count n is already per tenant; what changes is N, from the
  # shard to the user's points, which compresses the IDF of terms common in
  # the user's own vault toward 0. Independent of the retrieval filter.
  # The user clause follows the layout (`match_filter/2`): v5 points carry
  # the tenant under `u`, so a bare `user_id` corpus is empty once the legacy
  # fields are dropped (#2198).
  defp maybe_tenant_idf(leg, search_opts) do
    if Keyword.get(search_opts, :tenant_idf, false) do
      user = match_filter(:user, Keyword.fetch!(search_opts, :user_id))
      idf = %{idf: %{corpus: %{must: [user]}}}
      Map.update(leg, :params, idf, &Map.merge(&1, idf))
    else
      leg
    end
  end

  @doc """
  Hybrid search: the dense and keyword legs run as one `/points/query/batch`
  request and are fused here by `Engram.Search.Fusion.hybrid/2`, so
  fused-score ties break the same way every time (server-side RRF orders
  them arbitrarily). `sparse` is `%{indices, values}`. Tenant filter is
  applied to BOTH legs (load-bearing: the sparse inverted index is global).
  Each leg fetches `:limit` ids and scores only; the fused `:limit` points
  then come back in one retrieve with the dense vector when `:with_vector`
  asks (MMR); without it there is no retrieve at all.
  The legs carrying payload and vectors returned up to 2x the bytes for
  points fusion drops.
  """
  def hybrid_search(col \\ nil, dense, sparse, search_opts) do
    col = col || collection()
    limit = Keyword.get(search_opts, :limit, 5)

    instrument(:hybrid_search, fn ->
      with {:ok, legs} <- batch_legs(col, dense, sparse, search_opts),
           do: fuse(col, legs, limit, search_opts)
    end)
  end

  @doc """
  `hybrid_search/4`'s two ranked legs, unfused (one `/points/query/batch`):
  a post-filtered search reads their notes before it fuses them (`fuse/4`
  `:scope_first`), outside the search's vector-store slot.
  """
  @spec hybrid_legs(String.t() | nil, term(), map(), keyword()) ::
          {:ok, [[map()]]} | {:error, term()}
  def hybrid_legs(col \\ nil, dense, sparse, search_opts),
    do:
      instrument(:hybrid_search, fn ->
        batch_legs(col || collection(), dense, sparse, search_opts)
      end)

  @doc """
  `fuse/4` timed as `:hybrid_search` (its `:with_vector` retrieve is the
  only request), for a caller that fused `hybrid_legs/4` itself: the
  post-filtered search, whose note read sits between the two.
  """
  @spec timed_fuse(String.t() | nil, [[map()]], pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def timed_fuse(col, legs, limit, search_opts),
    do: instrument(:hybrid_search, fn -> fuse(col, legs, limit, search_opts) end)

  defp batch_legs(col, dense, sparse, search_opts) do
    search_opts = using_dense(col, search_opts)

    opts =
      [json: Engram.Json.fragment(hybrid_search_body(dense, sparse, search_opts))] ++
        req_opts(:search)

    do_query(col, "/points/query/batch", opts, &batch_results/1)
  end

  @doc """
  Fuses ranked legs (hits with `:qdrant_id` and `:score`, best first) by
  point id (`Search.Fusion.hybrid/2`, weighted by `:fusion_shape`, a
  `Fusion.shape/1`, default `:natural`), keeps `limit`, and retrieves the
  dense vectors when `:with_vector` asks. Shared by `hybrid_search/4` and a
  keyword store whose leg runs outside this service
  (`Engram.KeywordStore.Tantivy`). `:scope_first` (a post-filtered search:
  a MapSet of the legs' in-scope point ids) fuses the scope's ranks, not
  the tenant's (`scope_first/1`). `:mark_dense_only` (a quoted search,
  `Engram.Search.PhraseCheck`) puts `dense_only: true` on each hit the
  keyword leg did not return.
  """
  @spec fuse(String.t() | nil, [[map()]], pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def fuse(col, legs, limit, search_opts) do
    legs = Enum.map(legs, fn leg -> Enum.map(leg, &%{id: &1.qdrant_id, score: &1.score}) end)
    first = scope_first(search_opts[:scope_first])

    fused =
      legs
      |> Enum.map(first)
      |> Fusion.hybrid(Keyword.get(search_opts, :fusion_shape, :natural))
      |> first.()
      |> Enum.take(limit)

    hits = for %{id: id, score: score} <- fused, do: %{qdrant_id: id, score: score}
    hits = if search_opts[:mark_dense_only], do: mark_dense_only(hits, legs), else: hits

    # With nothing to fetch, the fused ids are the result: a point deleted
    # since the legs has no chunk row either, and search drops it there.
    if Keyword.get(search_opts, :with_vector, false),
      do: do_attach_vectors(col || collection(), hits),
      else: {:ok, hits}
  end

  defp mark_dense_only(hits, [_dense, keyword]) do
    found = MapSet.new(keyword, & &1.id)

    Enum.map(hits, fn hit ->
      if MapSet.member?(found, hit.qdrant_id), do: hit, else: Map.put(hit, :dense_only, true)
    end)
  end

  # The keyword leg failed: its silence says nothing about a hit.
  defp mark_dense_only(hits, _dense_alone), do: hits

  @doc """
  `hits` (each with a `:qdrant_id`), in order, each given its point's dense
  `:vector` by one retrieve. A hit the retrieve does not return, or whose
  point has no dense vector, keeps its place with `vector: nil`: a keyword
  hit from a store outside this collection may have no point here (MMR
  scores a nil vector by relevance alone), and a point deleted since the
  search has no chunk row either, so search drops it there. Shared by
  `fuse/4` and a keyword store that ranks outside this service
  (`Engram.KeywordStore.Tantivy`).
  """
  @spec attach_vectors(String.t() | nil, [map()]) :: {:ok, [map()]} | {:error, term()}
  def attach_vectors(col \\ nil, hits),
    do: instrument(:retrieve, fn -> do_attach_vectors(col || collection(), hits) end)

  defp do_attach_vectors(_col, []), do: {:ok, []}

  defp do_attach_vectors(col, hits) do
    opts = [with_vector: [DenseVectors.read_name(col)]]

    with {:ok, points} <- do_retrieve(col, Enum.map(hits, & &1.qdrant_id), opts) do
      vectors = Map.new(points, &{&1.qdrant_id, Map.get(&1, :vector)})
      {:ok, Enum.map(hits, &Map.put(&1, :vector, Map.get(vectors, &1.qdrant_id)))}
    end
  end

  # The payload keys `search_results/1` reads for a v3/v4 hit's text and
  # display fields (Task 15.7), plus `u`, which only marks a v5 point (its AAD
  # is implied bound).
  @fallback_payload ~w(text title heading_path source_path tags text_nonce
                       title_nonce heading_path_nonce aad_version u)

  @doc """
  The payload include list of search's text fallback: the text keys, for the
  hits whose chunk row has no text (v3/v4 points, rows written before the
  text columns); the row gives the vault. Every ranked query asks for no
  payload: the chunk row holds the text, heading and vault, and the note row
  the display fields.
  """
  @spec fallback_payload() :: [String.t()]
  def fallback_payload, do: @fallback_payload

  @doc """
  The given points, as search results without scores: `:with_payload` an
  include list (default `false`), `:with_vector` true for the dense vector, the
  most exact one stored (`DenseVectors.copy_names/1`): an index pass writes it
  back. A missing point is left out. Search's payload-text fallback (Task 15.8)
  calls it once per search with every hit that needs it.
  """
  @spec retrieve(String.t() | nil, [String.t()], keyword()) :: {:ok, [map()]} | {:error, term()}
  def retrieve(col \\ nil, ids, opts),
    do: instrument(:retrieve, fn -> do_retrieve(col || collection(), ids, opts) end)

  defp do_retrieve(_col, [], _opts), do: {:ok, []}

  defp do_retrieve(col, ids, opts) do
    body = %{ids: ids, with_payload: Keyword.get(opts, :with_payload, false)}

    ask = fn body ->
      do_query(
        col,
        "/points",
        [json: Engram.Json.fragment(body)] ++ req_opts(:search),
        &{:ok, search_results(&1)}
      )
    end

    case Keyword.get(opts, :with_vector, false) do
      false ->
        ask.(body)

      true ->
        with_names(
          col,
          &{:ok, DenseVectors.copy_names(&1)},
          &ask.(Map.put(body, :with_vector, &1))
        )

      names ->
        ask.(Map.put(body, :with_vector, names))
    end
  end

  # `:scope_first` (a post-filtered search, `Engram.Search`): the legs'
  # in-scope point ids. Each leg, then the fused list, is ordered in-scope
  # first (stable), so the ranks fused are the scope's own, as an id-scoped
  # search fuses them: fused over the tenant's ranks, a post-filtered hybrid
  # page kept only 89-90% of the id path's top 10 (k = 2 weighs rank hard;
  # `SearchLargeFolderRecallTest`). Lengths are unchanged, so a full leg
  # still reads as "Qdrant had more". Absent: no reordering at all
  # (`SearchFuseGuardTest`).
  defp scope_first(nil), do: &Function.identity/1

  defp scope_first(%MapSet{} = inside) do
    fn hits ->
      {in_scope, out} = Enum.split_with(hits, &MapSet.member?(inside, &1.id))
      in_scope ++ out
    end
  end

  @doc false
  def hybrid_search_body(dense, sparse, search_opts) do
    filter = build_tenant_filter(search_opts)
    limit = Keyword.get(search_opts, :limit, 5)

    dense_leg =
      %{
        query: DenseVectors.fit(dense, using(search_opts)),
        using: using(search_opts),
        filter: filter,
        limit: limit,
        with_payload: false
      }
      |> then(fn leg ->
        case quantization_params(search_opts) do
          nil -> leg
          params -> Map.put(leg, :params, params)
        end
      end)

    sparse_leg = %{
      query: %{indices: sparse.indices, values: sparse.values},
      using: "keyword",
      filter: filter,
      limit: limit,
      with_payload: false
    }

    %{searches: [dense_leg, maybe_tenant_idf(sparse_leg, search_opts)]}
  end

  @doc """
  The ids among `point_ids` whose points hold the dense vector searches read
  (`DenseVectors.read_name/1`). A recommend positive without one is refused for the whole request, and sparse-only
  points (frontmatter, data, canvas, base) are normal. One page per
  `max_ids/0` ids: the `has_id` filter caps each page's matches at its batch.
  """
  def dense_point_ids(col \\ nil, point_ids)
  def dense_point_ids(_col, []), do: {:ok, []}

  def dense_point_ids(col, point_ids) do
    dense = DenseVectors.read_name(col || collection())

    point_ids
    |> Enum.chunk_every(@max_ids)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      filter = %{must: [%{has_id: batch}, %{has_vector: dense}]}

      case scroll(col, filter: filter, with_payload: false, limit: length(batch)) do
        {:ok, %{points: points}} -> {:cont, {:ok, [Enum.map(points, & &1["id"]) | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, pages} -> {:ok, pages |> Enum.reverse() |> Enum.concat()}
      error -> error
    end
  end

  @doc """
  Points similar to the given stored points: Qdrant averages their dense
  vectors (`average_vector`) and searches with the centroid. No embed call.
  The given points are excluded from the results. Same options as `search/3`.
  """
  def recommend(col \\ nil, point_ids, search_opts) do
    col = col || collection()
    search_opts = using_dense(col, search_opts)

    instrument(:recommend, fn ->
      do_search(
        col,
        [json: Engram.Json.fragment(recommend_body(point_ids, search_opts))] ++ req_opts(:search)
      )
    end)
  end

  @doc false
  def recommend_body(point_ids, search_opts) do
    %{
      query: %{recommend: %{positive: point_ids, strategy: "average_vector"}},
      using: using(search_opts),
      filter: search_opts |> build_tenant_filter() |> without_points(point_ids),
      limit: Keyword.get(search_opts, :limit, 5),
      with_payload: false
    }
    |> then(fn b ->
      case quantization_params(search_opts) do
        nil -> b
        params -> Map.put(b, :params, params)
      end
    end)
    |> maybe_with_vector(search_opts)
  end

  # One `has_id` per `max_ids/0` ids: `not A and not B` is `not (A or B)`, and
  # each condition stays under the Cloud `condition_max_size`.
  # ponytail: a note past ~110k points (64 filter conditions) still trips
  # `filter_max_conditions`; average a sample of its points if one appears.
  defp has_ids(point_ids), do: id_blocks(point_ids, &%{has_id: &1})

  # One condition per `max_ids/0` ids (`has_id`, `n` any).
  defp id_blocks(ids, condition), do: ids |> Enum.chunk_every(@max_ids) |> Enum.map(condition)

  # The body is decoded in Rust (`Engram.Json`): with vectors
  # requested it is ~200 x 1024 floats, 2.3 MB of JSON that took Jason ~290 ms
  # per search, ten times the MMR pass that consumes it.
  # The `qdrant.query` span covers the HTTP call only, with no attributes
  # (the body holds the query vector and tenant filter).
  defp do_search(col, opts), do: do_query(col, "/points/query", opts, &{:ok, search_results(&1)})

  # `/points/query/batch` answers a list of `%{"points" => [...]}`, one per
  # request in order; it comes back as a list of hit lists.
  defp batch_results(result) when is_list(result), do: {:ok, Enum.map(result, &search_results/1)}
  defp batch_results(other), do: {:error, {200, other}}

  defp do_query(col, path, opts, parse) do
    {timeout_s, opts} = Keyword.pop(opts, :server_timeout_s, server_timeout_s(:search))

    resp =
      Tracer.with_span "qdrant.query" do
        Req.post(
          "#{base_url()}/collections/#{col}#{path}",
          opts ++ [params: [timeout: timeout_s], decode_body: false]
        )
        |> Engram.Observability.Otel.mark_http_result()
      end

    case resp do
      {:ok, %{status: 200, body: raw}} when is_binary(raw) ->
        case Engram.Json.decode(raw, max_values: :infinity) do
          {:ok, %{"result" => result}} -> parse.(result)
          {:ok, other} -> {:error, {200, other}}
          {:error, _} -> {:error, {200, raw}}
        end

      {:ok, %{status: status, body: body} = resp} ->
        {:error, {status, decode_error_body(resp, body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What Req's default decoding produced before `decode_body: false`: JSON by
  # content type is decoded, anything else stays raw.
  defp decode_error_body(resp, body) when is_binary(body) do
    json? = Enum.any?(Req.Response.get_header(resp, "content-type"), &(&1 =~ "json"))

    case json? && Engram.Json.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp decode_error_body(_resp, body), do: body

  defp search_results(result) do
    points = if is_list(result), do: result, else: result["points"] || []

    Enum.map(points, fn p ->
      payload = p["payload"] || %{}

      %{
        score: p["score"],
        vector: DenseVectors.of_point(p),
        text: Map.get(payload, "text"),
        title: Map.get(payload, "title"),
        heading_path: Map.get(payload, "heading_path"),
        # #590: new points carry no plaintext source_path/tags — these
        # read nil/[] and Search.rehydrate_display_fields/2 refills them
        # from the encrypted notes row. Kept as a fallback for old points
        # not yet stripped by the backfill (delete_leaked_plaintext_keys).
        source_path: Map.get(payload, "source_path"),
        tags: Map.get(payload, "tags") || [],
        vault_id: Map.get(payload, "vault_id"),
        qdrant_id: p["id"],
        # Nonce keys are only present on encrypted-vault chunks; nil otherwise.
        text_nonce: Map.get(payload, "text_nonce"),
        title_nonce: Map.get(payload, "title_nonce"),
        heading_path_nonce: Map.get(payload, "heading_path_nonce"),
        # T3.6 — present on AAD-bound payloads (>= v2). Drives the
        # bind-vs-empty AAD decision in `Engram.Crypto.qdrant_aad/3`.
        aad_version: Map.get(payload, "aad_version"),
        format: if(Map.has_key?(payload, PayloadKeys.short(:user_id)), do: :v5)
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
    end)
  end
end
