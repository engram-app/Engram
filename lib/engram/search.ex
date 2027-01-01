defmodule Engram.Search do
  @moduledoc """
  Two-stage search: embed query → Qdrant similarity (4x candidates) →
  reranker (blend scores) → return top N results.

  Both embedder and reranker are config-driven behaviours:
  - `:embedder`  — Engram.Embedders.Voyage | .Ollama | any Engram.Embedder impl
  - `:reranker`  — Engram.Rerankers.Jina | .None | any Engram.Reranker impl
  """

  alias Engram.DailyBudget
  alias Engram.EmbedCeiling
  alias Engram.Indexing.TrashedVectors
  alias Engram.KeywordIndex
  alias Engram.KeywordStore
  alias Engram.Logger.Metadata
  alias Engram.Notes.Helpers
  alias Engram.Parsers.Markdown
  alias Engram.Search.Dense4Shadow
  alias Engram.Search.FieldFilters
  alias Engram.Search.Fusion
  alias Engram.Search.Gate
  alias Engram.Search.MMR
  alias Engram.Search.NameTerms
  alias Engram.Search.NoteFilter
  alias Engram.Search.PhraseCheck
  alias Engram.Search.SearchProfile
  alias Engram.Search.VectorOutage
  alias Engram.Vector.Qdrant

  alias OpenTelemetry.Tracer

  require Logger

  defp collection, do: Qdrant.collection_name()

  defp embedder, do: Application.get_env(:engram, :embedder, Engram.Embedders.Voyage)

  defp reranker, do: Application.get_env(:engram, :reranker, Engram.Rerankers.None)

  defp reranker_active?, do: reranker() != Engram.Rerankers.None

  defp query_embed_model, do: Application.get_env(:engram, :query_embed_model)

  defp embed_for_search(query, model) do
    # `purpose: :query` routes through a separate Voyage rate-limit bucket
    # so a bulk indexing burst can't starve synchronous user search. `model`
    # comes from the per-user SearchProfile; nil falls back to the global
    # query-embed model (or the embedder default when that too is unset).
    Gate.pool_busy(:query_embed, fn ->
      case model || query_embed_model() do
        nil -> embedder().embed_texts([query], purpose: :query)
        m -> embedder().embed_texts([query], model: m, purpose: :query)
      end
    end)
  end

  @doc """
  Notes similar to a stored note, from that note's chunk points (`point_ids`)
  via Qdrant recommend. Same vault guard, entitlement, filters and grouping as
  `search/4`, but NO `ai_searches_per_day` spend: that budget meters the query
  embed, and this path makes none. Results are grouped per note.
  """
  def similar(user, vault, point_ids, opts \\ []) when is_list(point_ids) and point_ids != [] do
    with :ok <- vault_ids_present?(vault, opts),
         :ok <- cross_vault_entitlement(user, opts) do
      Gate.admit(user.id, fn ->
        do_search_instrumented(
          user,
          vault,
          {:similar, point_ids},
          Keyword.merge(opts, mode: :similar, group_by_note: true)
        )
      end)
    end
  end

  @doc """
  Search notes for a user within a vault. Returns {:ok, results} where each result has:
  score, text, title, heading_path, source_path, tags.

  Pass `vault: nil` with `cross_vault: true` in opts to search across all user vaults
  (requires billing feature check).

  Options:
  - `:limit`       — number of results (default 5)
  - `:tags`        — filter to notes with any of these tags
  - `:folder`      — filter to notes in this folder
  - `:type`: filters to notes whose OKF frontmatter `type` matches (HMAC'd)
  - `:created_after`/`:created_before`: filters to OKF `created` DateTime bounds
  - `:updated_after`/`:updated_before`: filters to OKF `timestamp` DateTime bounds
  - `:cross_vault` — when true, search across all vaults (billing-gated)
  """
  def search(user, vault, query, opts \\ []),
    do: Dense4Shadow.after_search(fn -> checked_search(user, vault, query, opts) end)

  defp checked_search(user, vault, query, opts) do
    # Entitlement BEFORE budget, and both ahead of the telemetry span.
    #
    # Order is load-bearing: a cross-vault search the user is not entitled to is
    # refused for a DIFFERENT reason, so charging a token for it bills them for
    # a search they never got. Unreachable on stock tiers today (Free caps
    # `vaults_cap` at 1, and Starter — the tier with vaults but no cross-vault —
    # has no search cap), but a per-user override on either key makes it live.
    #
    # Ahead of the span because a refused search never ran: counting it in the
    # duration / result-count histograms would skew both.
    #
    # `vault_ids_present?` is ahead of everything else: `vault_ids: []` means
    # the caller's credential can reach zero vaults, and the one thing that
    # must never happen is treating that as "no filter" and running an
    # unfiltered cross-vault search (#729). Refuse before billing/budget even
    # look at the request, and long before a Qdrant query could be built.
    with :ok <- vault_ids_present?(vault, opts),
         :ok <- validate_input(query, opts),
         :ok <- cross_vault_entitlement(user, opts),
         {:ok, opts} <- resolve_field_filters(user, opts) do
      # `ai_searches_per_day` is metered HERE, at the cost site every
      # retrieval passes through (the Voyage embed happens inside), so a new
      # caller inherits metering (#1527). `Engram.DailyBudget` owns the
      # counter, the copy and the refusal analytics. There is no exemption:
      # `MCP.Handlers.auto_place_folder/4` is charged like any search and
      # degrades on a refusal (default folder) instead of failing the write.
      #
      # The budget is checked before the search (an over-cap user is refused
      # before any embed) and charged after it, whatever it returned or
      # raised, unless it came back busy: admission, a Qdrant slot or our own
      # connection pool turned it away, so it served nothing and costs no token.
      Gate.admit(user.id, fn ->
        with :ok <- DailyBudget.check(user, :ai_searches_per_day, opts) do
          try do
            do_search_instrumented(user, vault, query, opts)
          catch
            kind, reason ->
              DailyBudget.charge(user, :ai_searches_per_day, opts)
              :erlang.raise(kind, reason, __STACKTRACE__)
          else
            {:error, :search_busy} = busy ->
              busy

            result ->
              tap(result, fn _ -> DailyBudget.charge(user, :ai_searches_per_day, opts) end)
          end
        end
      end)
    end
  end

  # `:fields` (frontmatter key filters) are validated ONCE per request,
  # before the budget is spent: an unknown key is an explicit error, never an
  # empty result (`Engram.Search.FieldFilters`). Postgres resolves them
  # (`Engram.Search.NoteFilter`, from the same parse).
  defp resolve_field_filters(user, opts) do
    case Keyword.get(opts, :fields, []) do
      [] ->
        {:ok, opts}

      fields ->
        with {:ok, fk} <- field_filter_key(user, fields),
             {:ok, _specs} <- FieldFilters.to_specs(to_string(user.id), fk, fields),
             do: {:ok, opts}
    end
  end

  # A user with no DEK has written no keys, so every key is unknown to them.
  # Any other key error (KMS, unwrap) passes through as itself.
  defp field_filter_key(user, [first | _]) do
    case Engram.Crypto.dek_filter_key(user) do
      {:ok, fk} -> {:ok, fk}
      {:error, :no_dek} -> {:error, {:unknown_field, field_name(first)}}
      {:error, _} = error -> error
    end
  end

  defp field_name(%{} = f),
    do: String.slice(to_string(f["key"] || f[:key]), 0, FieldFilters.max_echo())

  defp field_name(other), do: String.slice(inspect(other), 0, FieldFilters.max_echo())

  # Voyage's context window is 32k tokens and a token is at least one byte,
  # so a query this size always fits, with room. Real queries are far
  # shorter; one this long is a pasted document.
  @max_query_bytes 8_192

  @doc "The longest query, in bytes, `search/4` accepts."
  def max_query_bytes, do: @max_query_bytes

  @doc """
  Refuses a search input that a downstream service would refuse later,
  before the search is billed:

    * `{:error, :query_too_long}` past `max_query_bytes/0`. The query embed
      runs with `truncation: false`, so Voyage would 400 and the search lose
      its dense leg;
    * `{:error, :too_many_tags}` past `Qdrant.max_ids/0` tags (one
      `match.any` condition; Qdrant Cloud's strict `condition_max_size`
      400s a bigger one).
  """
  @spec validate_input(term(), keyword()) :: :ok | {:error, :query_too_long | :too_many_tags}
  def validate_input(query, opts) do
    max_ids = Qdrant.max_ids()

    cond do
      is_binary(query) and byte_size(query) > @max_query_bytes -> {:error, :query_too_long}
      too_many?(Keyword.get(opts, :tags), max_ids) -> {:error, :too_many_tags}
      true -> :ok
    end
  end

  defp too_many?(tags, max) when is_list(tags), do: length(tags) > max
  defp too_many?(_tags, _max), do: false

  @doc """
  The caller-facing copy for `{:error, :keyword_degraded}`: a keyword-mode
  search while kwsearch is down and the sparse store is no longer written
  (`Engram.KeywordStore`). REST sends it with a 503, MCP as the tool error.
  """
  @spec keyword_unavailable_message() :: String.t()
  def keyword_unavailable_message,
    do:
      "Keyword search is temporarily unavailable. Try again shortly, or use hybrid or vector mode."

  @doc """
  The caller-facing message for a `validate_input/2` refusal, `nil` for any
  other reason. `param` names the caller's field the query came from
  (MCP `suggest_folder` passes its `description`).
  """
  @spec input_error_message(term(), String.t()) :: String.t() | nil
  def input_error_message(reason, param \\ "query")

  def input_error_message(:query_too_long, param),
    do: "#{param}: at most #{@max_query_bytes} bytes; use a shorter #{param}"

  def input_error_message(:too_many_tags, _param),
    do: "tags: at most #{Qdrant.max_ids()} per search"

  def input_error_message(:folder_subtree_too_large, _param),
    do:
      "folder: more than #{Qdrant.max_ids()} subfolders; " <>
        "search a deeper folder"

  def input_error_message({:unknown_field, key}, _param),
    do: "fields: no note in this account has the frontmatter key #{inspect(key)}"

  def input_error_message({:field_not_indexed, key}, _param),
    do:
      "fields: #{inspect(key)} is not indexed (this account reached its field limit, " <>
        "so new frontmatter keys are not filterable)"

  def input_error_message({:reserved_field, key}, _param),
    do: "fields: #{inspect(key)} is not filterable"

  def input_error_message({:invalid_field_filter, key}, _param),
    do:
      "fields: invalid filter on #{inspect(key)}; use {key, op, value} with op " <>
        "eq, in (a list of at most 100), gt, gte, lt, lte, after, before or missing"

  def input_error_message({:too_many_field_filters, max}, _param),
    do: "fields: at most #{max} field filters per search"

  def input_error_message(_reason, _param), do: nil

  # Fail closed: an explicit empty `vault_ids` means the credential's accessible
  # set is empty, so refuse rather than let it fall through to unfiltered
  # cross-vault (#729). `vault_ids` omitted entirely keeps its existing,
  # unrelated meaning — only the explicit empty-list case is refused.
  #
  # Keyed on whether the search will EFFECTIVELY run cross-vault, not on `vault`
  # being nil: `do_search_instrumented/4` nils the vault LATER when
  # `cross_vault: true`, so the REST path — which always passes the concrete
  # vault VaultPlug resolved — walked straight past the earlier `nil`-only
  # clause, i.e. the guard was bypassed on exactly the path it was written for.
  #
  # Truthiness rather than `== true`: `SearchController` reads `cross_vault`
  # straight off request params, so `?cross_vault=true` arrives as the STRING
  # "true". Every other reader of the opt (`cross_vault_entitlement/2`,
  # `do_search_instrumented/4`) is a bare `if`, so matching on the boolean here
  # would make this guard the one place that disagrees about what cross-vault
  # means.
  defp vault_ids_present?(vault, opts) do
    cross_vault? = is_nil(vault) or !!Keyword.get(opts, :cross_vault, false)

    case {cross_vault?, Keyword.get(opts, :vault_ids)} do
      {true, []} -> {:error, :no_accessible_vaults}
      _ -> :ok
    end
  end

  defp cross_vault_entitlement(user, opts) do
    if Keyword.get(opts, :cross_vault, false) do
      cross_vault_allowed(user, opts)
    else
      :ok
    end
  end

  # Times one search phase into `[:engram, :search, :phase]` (duration in
  # native units, `phase` the only label: bounded, no user or query). A phase
  # that runs twice in one search (a widened post-filter round) emits twice.
  defp phase(name, fun) do
    start = System.monotonic_time()

    try do
      fun.()
    after
      :telemetry.execute(
        [:engram, :search, :phase],
        %{duration: System.monotonic_time() - start},
        %{phase: name}
      )
    end
  end

  defp do_search_instrumented(user, vault, query, opts) do
    cross_vault = Keyword.get(opts, :cross_vault, false)
    started_at = System.monotonic_time(:millisecond)

    # engram-app/engram-infra#340 — emit
    # [:engram, :search, :request, :start/:stop] for the PromEx Search plugin.
    # Hand-rolled (not `:telemetry.span/3`) so result_count is a measurement
    # — `:telemetry.span` only allows extra metadata, not measurements.
    # Cardinality contract: no user_id, vault_id, or query string.
    rerank = rerank_label(user)
    start_mono = System.monotonic_time()
    start_meta = %{cross_vault: cross_vault, rerank: rerank}

    :telemetry.execute(
      [:engram, :search, :request, :start],
      %{system_time: System.system_time(), monotonic_time: start_mono},
      start_meta
    )

    # Entitlement is already checked in `search/4`, ahead of the budget spend —
    # `cross_vault` here only selects the nil vault filter.
    vault = if cross_vault, do: nil, else: vault
    {filter, filter_tags} = resolve_filter(user, vault, opts)
    # The mode the search actually runs (over the embed ceiling a dense
    # search runs keyword-only), so the failure log names the right store.
    opts = Keyword.put(opts, :mode, opts |> Keyword.get(:mode, :hybrid) |> ceiling_mode(user))

    result =
      do_search(user, vault, query, opts, filter)
      |> then(fn result ->
        phase(:build, fn -> result |> scrub_result_utf8() |> window_texts(query) end)
      end)

    log_failure(result, opts, started_at)
    result = unwrap_embed_failure(result)

    emit_search_performed(
      user,
      result,
      started_at,
      cross_vault,
      Map.put(DailyBudget.surface_prop(opts), :quoted, quoted_phrases(query) != [])
    )

    :telemetry.execute(
      [:engram, :search, :request, :stop],
      %{
        duration: System.monotonic_time() - start_mono,
        result_count: result_count(result)
      },
      Map.merge(filter_tags, %{
        status: search_status(result),
        cross_vault: cross_vault,
        rerank: rerank,
        empty: match?({:ok, []}, result)
      })
    )

    result
  end

  # Filter telemetry (#2697). Filter usage was unobservable: which keys a
  # search sets (span only, sorted keys, never values), how its scope
  # resolved, whether it filtered and who asked (request counter labels), and
  # how long Postgres took to resolve it. Filter-only listings count apart
  # (`filter_page/4`).
  defp resolve_filter(user, vault, opts) do
    keys = NoteFilter.keys(opts)

    {filter, scope, path, ids} =
      if keys == [] do
        {search_filter(user, vault, opts), :none, :none, "none"}
      else
        start = System.monotonic_time()
        filter = search_filter(user, vault, opts)
        scope = scope_label(filter)
        {path, ids} = {path_label(scope), ids_label(filter)}

        :telemetry.execute(
          [:engram, :search, :filter_resolve],
          %{duration: System.monotonic_time() - start},
          %{scope: scope, path: path, ids: ids}
        )

        {filter, scope, path, ids}
      end

    Tracer.set_attributes(%{
      "engram.search.filters" => Enum.join(keys, ","),
      "engram.search.scope" => Atom.to_string(scope),
      "engram.search.path" => Atom.to_string(path),
      "engram.search.ids" => ids
    })

    {filter, %{filtered: keys != [], scope: scope, surface: surface_label(opts)}}
  end

  defp scope_label({:ok, [note_scope: {kind, _ids}], _within}) when kind in [:ids, :exclude],
    do: kind

  defp scope_label({:ok, [], {_vaults, _filter, _sample}}), do: :too_wide
  # Postgres matched no note: an empty id scope.
  defp scope_label(:no_match), do: :ids
  defp scope_label(_none_or_error), do: :none

  # How Qdrant gets the scope: note ids on `n` (`ids`, `exclude`) or the
  # tenant, post-filtered in Postgres (`too_wide`).
  defp path_label(:too_wide), do: :post_filter
  defp path_label(:none), do: :none
  defp path_label(_ids_or_exclude), do: :ids

  # The note ids sent to Qdrant, bucketed (a count, never the ids): the
  # large-folder threshold (`NoteFilter.post_filter_ids/0`, 1,024) and the
  # cap (`Qdrant.max_note_ids/0`, 10,240) are bucket edges.
  @ids_buckets [{0, "0"}, {99, "1-99"}, {1_023, "100-1023"}]

  defp ids_label({:ok, [note_scope: {_kind, ids}], _within}) do
    n = length(ids)
    Enum.find_value(@ids_buckets, "1024-10240", fn {max, label} -> if n <= max, do: label end)
  end

  defp ids_label(:no_match), do: "0"
  defp ids_label(_post_filter_none_or_error), do: "none"

  # The `surface` label: `opts[:surface]` (the analytics surface) folded to
  # mcp / rest / web / plugin, and `:internal` for searches no client asked
  # for (`internal: true`, note auto-placement) or with no surface at all.
  @surface_labels %{"mcp" => :mcp, "api" => :rest, "web" => :web, "obsidian_sync" => :plugin}

  # `opts` may be a keyword list or a map (a `NoteFilter.filter`).
  defp surface_label(opts) do
    if opts[:internal],
      do: :internal,
      else: Map.get(@surface_labels, opts[:surface], :internal)
  end

  @doc """
  A filter-only listing (no query): `NoteFilter.page/4` for each vault, in
  order, as `{:ok, [{vault, page}]}` or the first error. Counted once per
  call on its own counter (`[:engram, :search, :filter_page]`), not as a
  search: it touches no Qdrant, embedder or search budget. `opts` are the
  page opts plus `:surface` (or read from `filter`, where MCP passes it).
  """
  @spec filter_page(map(), [map()], NoteFilter.filter(), keyword()) ::
          {:ok, [{map(), %{notes: [Engram.Notes.Note.t()], next_cursor: String.t() | nil}}]}
          | {:error, Engram.Search.FieldFilters.error() | :invalid_cursor}
  def filter_page(user, vaults, filter, opts \\ []) do
    start = System.monotonic_time()

    result =
      Enum.reduce_while(vaults, {:ok, []}, fn v, {:ok, acc} ->
        case NoteFilter.page(user, v, filter, opts) do
          {:ok, page} -> {:cont, {:ok, [{v, page} | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> then(fn
        {:ok, pages} -> {:ok, Enum.reverse(pages)}
        err -> err
      end)

    count =
      case result do
        {:ok, pages} -> pages |> Enum.map(fn {_v, p} -> length(p.notes) end) |> Enum.sum()
        _ -> 0
      end

    :telemetry.execute(
      [:engram, :search, :filter_page],
      %{duration: System.monotonic_time() - start, result_count: count},
      %{
        status: search_status(result),
        surface: surface_label(if(opts[:surface], do: opts, else: filter)),
        empty: count == 0 and search_status(result) == :ok
      }
    )

    result
  end

  # Defensive: legacy notes may already hold invalid UTF-8 (stored before the
  # upsert-time scrub). Returning it raises Jason at the JSON boundary (a 500 for
  # MCP `search_notes` and the web `/api/search`), so guarantee valid UTF-8 in
  # every string field before results leave Search.
  @scrubbed_string_keys [:text, :title, :heading_path, :source_path]

  defp scrub_result_utf8({:ok, results}) when is_list(results),
    do: {:ok, Enum.map(results, &scrub_result_fields/1)}

  defp scrub_result_utf8(other), do: other

  defp scrub_result_fields(result) when is_map(result) do
    result =
      Enum.reduce(@scrubbed_string_keys, result, fn key, acc ->
        case Map.get(acc, key) do
          v when is_binary(v) -> Map.put(acc, key, Helpers.scrub_utf8(v, :search))
          _ -> acc
        end
      end)

    case Map.get(result, :tags) do
      tags when is_list(tags) ->
        Map.put(
          result,
          :tags,
          Enum.map(tags, &if(is_binary(&1), do: Helpers.scrub_utf8(&1, :search), else: &1))
        )

      _ ->
        result
    end
  end

  defp window_texts({:ok, results}, query) when is_list(results),
    do: {:ok, results |> collapse_floor_hits() |> Enum.map(&window_text(&1, query))}

  defp window_texts(other, _query), do: other

  @doc """
  Keeps only the first (best ranked) floor hit of each note. A floor point
  has no display text, and a large floored note holds one per MiB, so it
  could fill the results with empty snippets (review M3). Other hits, and
  their order, are untouched.
  """
  def collapse_floor_hits(results) do
    {kept, _seen} =
      Enum.flat_map_reduce(results, MapSet.new(), fn
        %{text: ""} = hit, seen ->
          key = {Map.get(hit, :vault_id), Map.get(hit, :source_path)}
          if MapSet.member?(seen, key), do: {[], seen}, else: {[hit], MapSet.put(seen, key)}

        hit, seen ->
          {[hit], seen}
      end)

    kept
  end

  # The stamp is only for the window: it does not leave Search.
  defp window_text(result, query) do
    case Map.pop(result, :chunker_version) do
      {chunker, %{text: text} = result} when is_binary(text) ->
        %{result | text: snippet(text, query, chunker)}

      {_chunker, result} ->
        result
    end
  end

  # The chunker caps a chunk's text at `Markdown.max_chunk/1` bytes, so a
  # longer hit text is a merged chunk (several chunks in one point under the
  # per-note cap, up to ~30 KB). Reranking saw all of it; what leaves Search
  # is a window. By the note's own stamp, not the build's: with `chunk_2x`
  # turned off again, v6 notes still hold 4 KB chunks.
  @snippet_chars 1_500
  # Context kept ahead of the first match.
  @snippet_lead 200

  @doc """
  A hit's display text. An ordinary chunk's comes back whole. A merged
  chunk's (over `Markdown.max_chunk/1` of `chunker`, the note's
  `chunker_version`) is a window of at most 1,500 characters: from
  just before the run of query-word matches (case-insensitive) that holds
  the most distinct query words, or with no match, or a non-text query (a
  similar-notes search), its first 1,500 characters.
  """
  def snippet(text, query, chunker \\ nil),
    do: if(byte_size(text) > Markdown.max_chunk(chunker), do: window(text, query), else: text)

  @doc "`text` cut to `chars` characters around the best match of `query`, as in `snippet/3`."
  def window(text, query, chars \\ @snippet_chars) do
    lead = min(@snippet_lead, div(chars, 4))

    case best_match(text, query, chars - lead) do
      nil ->
        String.slice(text, 0, chars)

      byte ->
        at = text |> binary_part(0, byte) |> String.length()
        start = max(0, min(at - lead, String.length(text) - chars))
        String.slice(text, start, chars)
    end
  end

  # Byte offset of the first match in the window (`width` bytes) holding the
  # most distinct query words; nil when none occurs. One pass over the sorted matches with a trailing pointer, so
  # a common word matching thousands of times stays linear. Byte widths stand
  # in for character widths, which only skews the choice on multi-byte text.
  defp best_match(text, query, width) when is_binary(query) do
    hits =
      query
      |> String.downcase()
      |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
      |> Enum.uniq()
      |> Enum.flat_map(fn word ->
        for [{at, _len}] <-
              Regex.scan(Regex.compile!(Regex.escape(word), "iu"), text, return: :index),
            do: {at, word}
      end)
      |> Enum.sort()

    case hits do
      [] -> nil
      _ -> densest_window(List.to_tuple(hits), width)
    end
  end

  defp best_match(_text, _query, _width), do: nil

  # Window [hits[i], hits[i] + width): `j` is one past its last hit, `counts`
  # its words. Returns the offset of the best window's first hit.
  defp densest_window(hits, width) do
    n = tuple_size(hits)

    {_j, _counts, {_best, at}} =
      Enum.reduce(0..(n - 1), {0, %{}, {0, nil}}, fn i, {j, counts, best} ->
        {start, _} = elem(hits, i)
        {j, counts} = extend(hits, n, j, counts, start + width)
        best = if map_size(counts) > elem(best, 0), do: {map_size(counts), start}, else: best
        {_, word} = elem(hits, i)
        {j, drop_word(counts, word), best}
      end)

    at
  end

  defp extend(hits, n, j, counts, limit) do
    case j < n and elem(hits, j) do
      {at, word} when at < limit ->
        extend(hits, n, j + 1, Map.update(counts, word, 1, &(&1 + 1)), limit)

      _ ->
        {j, counts}
    end
  end

  defp drop_word(counts, word) do
    case Map.fetch!(counts, word) do
      1 -> Map.delete(counts, word)
      c -> Map.put(counts, word, c - 1)
    end
  end

  # Cross-vault is a Pro billing feature on the web/API path. The MCP server
  # makes multi-vault search the default for every tier (product decision
  # 2026-07-10), so it passes `allow_cross_vault: true` to bypass the gate.
  # The MCP caller is responsible for narrowing to the credential's ACCESSIBLE
  # set — either by passing a concrete `vault` or, for a subset, by passing
  # `vault_ids`, which becomes an any-match Qdrant filter. Neither widens
  # beyond what the caller may see.
  defp cross_vault_allowed(user, opts) do
    if Keyword.get(opts, :allow_cross_vault, false) do
      :ok
    else
      Engram.Billing.check_feature(user, :cross_vault_search)
    end
  end

  defp search_status({:ok, _}), do: :ok
  defp search_status({:error, _}), do: :error

  defp result_count({:ok, results}) when is_list(results), do: length(results)
  defp result_count(_), do: 0

  # The double-quoted spans of a text query (none for `{:similar, ids}`).
  defp quoted_phrases(query) when is_binary(query), do: KeywordIndex.quoted_phrases(query)
  defp quoted_phrases(_query), do: []

  defp rerank_label(user) do
    case Engram.Billing.check_feature(user, :reranker_enabled) do
      :ok -> if reranker_active?(), do: :on, else: :off
      {:error, _} -> :off
    end
  end

  defp emit_search_performed(user, {:ok, results}, started_at, cross_vault, surface)
       when is_list(results) do
    latency_ms = System.monotonic_time(:millisecond) - started_at

    Engram.Analytics.track(
      user,
      "search_performed",
      Map.merge(surface, %{
        status: "ok",
        result_count: length(results),
        latency_ms: latency_ms,
        cross_vault: cross_vault
      })
    )
  end

  defp emit_search_performed(_user, _other, _started_at, _cross_vault, _surface), do: :ok

  # Context-boundary bound on the caller-supplied limit: the controller
  # clamps to 50, but MCP/console callers hit this module directly and
  # `limit` drives a 4x candidate-pool over-fetch into Qdrant.
  @max_context_limit 100

  @doc """
  Clamps a caller-supplied result limit to 1..#{@max_context_limit}.
  """
  @spec clamp_limit(integer()) :: pos_integer()
  def clamp_limit(n) when is_integer(n), do: n |> max(1) |> min(@max_context_limit)

  @doc """
  Maps a caller-supplied mode string to a search mode (unknown → `:hybrid`).

  The REST `mode` param and the MCP `mode` tool arg are the same closed enum, so
  the mapping lives here rather than once per transport.
  """
  @spec parse_mode(term()) :: :keyword | :vector | :hybrid
  def parse_mode("keyword"), do: :keyword
  def parse_mode("vector"), do: :vector
  def parse_mode(_), do: :hybrid

  # The opt key IS the request param name, so one list serves both transports.
  # Order is the order REST validates them in.
  @date_params [:created_after, :created_before, :updated_after, :updated_before]

  # No @spec: `[atom()]` is a supertype of the literal list's success typing and
  # dialyzer runs with `:underspecs`. See `Engram.OAuth.Client`'s note on the
  # same trade for its constant accessors.
  @doc "The date-bound opt keys `search/4` accepts (also their param names)."
  def date_params, do: @date_params

  @doc """
  The filter opts out of request params, for REST (`SearchController`) and
  MCP (`search_notes`) alike: `tags`, `folder`, `type`, `fields` (a list)
  and the date bounds (ISO 8601, parsed to `DateTime`). Returns the opts
  that parsed and the names of the params that did not (the date params
  first, in `date_params/0` order, then a wrong-shaped `tags` / `folder` /
  `type` / `fields`): REST refuses the first (422); MCP refuses them on a
  filter-only call and drops them beside a query.
  """
  @spec filter_opts(map()) :: {keyword(), [String.t()]}
  def filter_opts(params) do
    {plain, bad_plain} =
      Enum.reduce([{"tags", :tags}, {"folder", :folder}, {"type", :type}], {[], []}, fn
        {param, key}, {ok, bad} ->
          case params[param] do
            v when v in [nil, false] -> {ok, bad}
            v -> if shape?(key, v), do: {[{key, v} | ok], bad}, else: {ok, [param | bad]}
          end
      end)

    {fields, bad_fields} =
      case params["fields"] do
        nil -> {[], []}
        f when is_list(f) -> {[fields: f], []}
        _ -> {[], ["fields"]}
      end

    {dates, bad} =
      Enum.reduce(@date_params, {[], []}, fn key, {ok, bad} ->
        case date_param(params[to_string(key)]) do
          nil -> {ok, bad}
          {:ok, dt} -> {[{key, dt} | ok], bad}
          :error -> {ok, [to_string(key) | bad]}
        end
      end)

    {Enum.reverse(plain) ++ fields ++ Enum.reverse(dates),
     Enum.reverse(bad) ++ Enum.reverse(bad_plain) ++ bad_fields}
  end

  # `tags`: a tag or a list of them; `folder` / `type`: one string. Anything
  # else is the caller's error, not a crash further in (or a list joined into
  # one string).
  defp shape?(:tags, v) when is_list(v), do: Enum.all?(v, &is_binary/1)
  defp shape?(_key, v), do: is_binary(v)

  defp date_param(nil), do: nil

  defp date_param(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp date_param(_non_binary), do: :error

  defp do_search(user, vault, query, opts, filter) do
    # Hybrid, not dense-only, when the caller names no mode (MCP's
    # `suggest_folder` and note auto-placement). A note indexed while its
    # owner's embed budget was spent has only the sparse leg, so a dense-only
    # default cannot find it. Hybrid reaches both, and already degrades to
    # keyword when the query embed fails.
    # Already past `ceiling_mode/2` (`do_search_instrumented/4`).
    mode = Keyword.fetch!(opts, :mode)
    limit = opts |> Keyword.get(:limit, 5) |> clamp_limit()

    # On the grouped path `limit` is the NOTE count, not the chunk count.
    group? = Keyword.get(opts, :group_by_note, false)
    profile = SearchProfile.resolve(user)
    # Caller `:diversity` opt overrides the profile default; nil → profile
    # default. Clamped to [0.0, 1.0]. diversity > 0 ⇒ MMR pass ⇒ the pool
    # query brings the dense vectors back with it (one call).
    diversity = clamp_diversity(Keyword.get(opts, :diversity), profile.diversity)
    diversify? = diversity > 0.0

    # Over-fetch a candidate pool whenever we'll rerank (per-plan) OR diversify,
    # so MMR has more than `limit` to choose from. `candidate_pool` defaults to
    # 20 via the profile (SearchProfile.@default_pool).
    pool = max(limit * 4, profile.candidate_pool)
    # Grouped path ALWAYS over-fetches the pool: grouping needs more than
    # `note_limit` chunks to populate `note_limit` notes, and the full pool must
    # also survive the reranker so collapse_to_notes sees every candidate (even
    # at diversity 0, where it must not be starved down to `limit` chunks).
    # A similar_to query is `{:similar, ids}`, not text: nothing to rerank against.
    rerank_for_user? = reranker_active?() and profile.reranker and is_binary(query)
    page_fetch = if group? or rerank_for_user? or diversify?, do: pool, else: limit
    # A quoted phrase is checked against the top candidates (`PhraseCheck`),
    # so such a query fetches that many ids; the page is cut back after.
    phrases = if mode in [:keyword, :hybrid], do: quoted_phrases(query), else: []

    fetch_limit =
      if phrases == [], do: page_fetch, else: max(page_fetch, PhraseCheck.candidates())

    # Keep the whole pool through the reranker when diversifying or grouping so
    # MMR / collapse can see it; otherwise the reranker cuts straight to `limit`
    # (unchanged chunk-path behavior).
    rerank_keep = if group? or diversify?, do: pool, else: limit

    case filter do
      {:ok, filter_kw, within} ->
        {filter_kw, within} = hide_trashed({filter_kw, within}, user, vault, opts)

        # A filter Postgres could not narrow to `max_note_ids` notes either
        # way (or no `n` index) is searched over the whole tenant,
        # oversampled by its matching fraction (`oversample/1`), then
        # post-filtered.
        qdrant_limit =
          if within,
            do: min(fetch_limit * oversample(within), Qdrant.max_page()),
            else: fetch_limit

        search_opts =
          [user_id: to_string(user.id), limit: qdrant_limit]
          |> then(&put_vault_filter(&1, vault, opts))
          |> Keyword.merge(filter_kw)
          |> Keyword.put(:with_vector, diversify? and phrases == [])
          |> Keyword.put(:mark_dense_only, phrases != [])
          |> Keyword.put(:full_precision, profile.full_precision)
          |> Keyword.put(:tenant_idf, mode in [:keyword, :hybrid] and tenant_idf?(user))
          |> Keyword.put(:vector_outage, if(mode in [:keyword, :hybrid], do: VectorOutage.new()))
          |> embed_once(within, mode, query, profile)

        # The Postgres name leg (renamed titles and folders, S1) fuses into
        # whatever the Qdrant legs return, its notes narrowed to the filter
        # first (`in_scope/3`).
        legs =
          NameTerms.leg(
            fn opts -> phase(:retrieve, fn -> run_legs(mode, user, query, opts, profile) end) end,
            user,
            vault_scope(vault, opts),
            mode,
            query,
            &in_scope(&1, user, within)
          )

        load = &load_hits(&1, user, vault, within, search_opts)

        check = fn ranked ->
          wanted = {phrases, detect_query_language(query)}
          full? = &page_full?(&1, &2, group?, limit, page_fetch)

          ranked = ranked |> in_scope_hits(user, within) |> Enum.take(fetch_limit)

          with {:ok, {checked, hits}} <-
                 PhraseCheck.check(ranked, wanted, page_fetch, load, full?) do
            pool = Enum.take(checked, page_fetch)
            {:ok, {if(diversify?, do: pool_vectors(pool, user, search_opts), else: pool), hits}}
          end
        end

        with {:ok, ranked} <- ranked_hits(legs, user, search_opts, within, fetch_limit),
             {:ok, {decrypted, hits}} <-
               if(phrases == [], do: load.(ranked), else: check.(ranked)) do
          rerank_module = if rerank_for_user?, do: reranker(), else: Engram.Rerankers.None

          with {:ok, ranked} <-
                 phase(:rerank, fn -> rerank_module.rerank(query, decrypted, rerank_keep) end) do
            ranked |> rehydrate_display_fields(hits) |> diversify(group?, limit, diversity)
          end
        end

      :no_match ->
        {:ok, []}

      {:error, _} = error ->
        error
    end
  end

  # The ranked candidates with their text, and their rows: the Postgres rows
  # (`postgres_hits/2`), the scope check, the payload fallback, the decrypt.
  defp load_hits(ranked, user, vault, within, search_opts) do
    with {:ok, {candidates, hits}} <- postgres_hits(ranked, user),
         candidates = scoped(candidates, hits, within),
         {:ok, candidates} <- payload_fallback(candidates, hits, user, search_opts),
         vaults_by_id = load_candidate_vaults(user, vault, candidates),
         {:ok, decrypted} <-
           phase(:decrypt, fn -> decrypt_candidates(candidates, user, vaults_by_id, hits) end),
         do: {:ok, {decrypted, hits}}
  end

  # Whether these exact matches fill the page: enough for `limit` results
  # (notes when grouped), or for the whole pool the page is cut from.
  defp page_full?(exact, hits, group?, limit, pool) do
    results = if group?, do: Enum.uniq_by(exact, &hits[&1.qdrant_id].note_id), else: exact
    length(results) >= limit or length(exact) >= pool
  end

  # A quoted search's dense vectors for MMR, fetched after the cut: about 12
  # KB of JSON each, so for the pool and not for every candidate checked. A
  # failed or refused fetch leaves the pool in relevance order.
  defp pool_vectors(pool, user, search_opts) do
    opts = Keyword.put(search_opts, :with_vector, true)

    case phase(:retrieve, fn ->
           qdrant(user, fn -> {:ok, KeywordStore.Tantivy.with_vectors(pool, opts)} end)
         end) do
      {:ok, with_vectors} -> with_vectors
      {:error, _busy} -> pool
    end
  end

  # The search's filter opts and its post-filter: nil (no filter),
  # `{:scope, scope}` (the hits' notes checked against the resolved ids), or
  # a `{vaults, filter, sample}` oversampled post-filter. `:no_match` when no
  # note can match: no Qdrant request.
  #
  # Postgres resolves every filter (R3a: no point carries a filter field).
  # With the collection's `n` index the Qdrant filter is the note ids on `n`,
  # or `is_empty(n)` for a point not yet backfilled
  # (`Qdrant.build_tenant_filter/1`); every hit is then checked against the
  # scope by its chunk row's note, so such a point is found and never wrong.
  # Without the index (strict mode refuses an unindexed filter), the tenant
  # alone at the widest oversample, post-filtered. Never gated on the
  # `note_payload_stamps` ledger. The opts go to the resolver as they are: it
  # takes its own filter keys (the search opt names) and ignores the rest.
  defp search_filter(user, vault, opts) do
    cond do
      not note_filter().any?(opts) ->
        {:ok, [], nil}

      # No DEK, no encrypted notes: nothing can match, and no Qdrant request.
      Engram.Crypto.dek_filter_key(user) == {:error, :no_dek} ->
        :no_match

      true ->
        resolve_scope(user, filter_vaults(user, vault, opts), opts, Qdrant.n_filterable?())
    end
  end

  defp resolve_scope(user, vaults, opts, true = _n_filterable?) do
    case note_filter().resolve(user, vaults, opts, sample: true) do
      {:ok, {:ids, []}} -> :no_match
      {:ok, {:too_wide, sample}} -> {:ok, [], {vaults, opts, sample}}
      {:ok, scope} -> {:ok, [note_scope: scope], {:scope, scope}}
      {:error, _} = error -> error
    end
  end

  # No sample to size by: the widest oversample (`oversample/1`, 16x).
  defp resolve_scope(_user, vaults, opts, false), do: {:ok, [], {vaults, opts, {0, 0}}}

  # Trashed notes that keep their vectors for now
  # (`Engram.Indexing.TrashedVectors`) are dropped after Qdrant answers
  # (`postgres_hits/2`), so a folder just deleted could fill a whole page with
  # nothing. Up to `NoteFilter.post_filter_ids/0` of them go into the Qdrant
  # filter (thousands of ids on `n` are slow, #2727). With more, or no `n`
  # index, the page is oversampled and cut to live notes instead, as for a
  # `:too_wide` filter. A filter that names its notes, or is post-filtered
  # already, holds live notes only. Wait off: no query, nothing changes.
  defp hide_trashed({_kw, {:scope, {:ids, _ids}}} = filter, _user, _vault, _opts), do: filter
  defp hide_trashed({_kw, {_vaults, _filter, _n}} = filter, _user, _vault, _opts), do: filter

  defp hide_trashed({filter_kw, within} = filter, user, vault, opts) do
    cap = min(NoteFilter.post_filter_ids(), Qdrant.max_ids())

    vault_ids =
      case vault_scope(vault, opts) do
        {:vault, vault} -> [vault.id]
        {:ids, ids} -> ids
        :all -> nil
      end

    case TrashedVectors.note_ids(user.id, vault_ids, cap + 1) do
      [] ->
        filter

      trashed ->
        hidden = trashed ++ excluded(within)

        if length(trashed) <= cap and length(hidden) <= Qdrant.max_note_ids() and
             Qdrant.n_filterable?(),
           do: {Keyword.put(filter_kw, :note_scope, {:exclude, hidden}), within},
           else: {[], {filter_vaults(user, vault, opts), opts, {1, 1}}}
    end
  end

  defp excluded({:scope, {:exclude, ids}}), do: ids
  defp excluded(nil), do: []

  # The most a `:too_wide` search fetches: 16x the page, in at most two rounds.
  @widen_factor 16

  # The first round's oversample: twice the pool that holds the page at the
  # matching fraction of the resolver's bounded sample (`matched / sampled`),
  # at most `@widen_factor`. A sample with no match (a sparse filter, or an
  # empty vault) is the most, 16x.
  #
  # A note-scoped search drops in Postgres the points without `n` it lets
  # through; until the backfill is done (the ledger) there can be many, so
  # it fetches the widest pool, in one round. Done: the page size. The
  # ledger read is cached once done (`DataMigrations.done?/2`).
  defp oversample({:scope, _scope}),
    do: if(Engram.DataMigrations.NotePayloadStamps.done?(), do: 1, else: @widen_factor)

  defp oversample({_vaults, _filter, {0, _sampled}}), do: @widen_factor

  defp oversample({_vaults, _filter, {matched, sampled}}),
    do: min(div(2 * sampled + matched - 1, matched), @widen_factor)

  # The Postgres note-filter resolver (`{:ids, _} | {:exclude, _} |
  # :too_wide`, `within:` for the post-filter), a seam so tests stub it.
  defp note_filter, do: Engram.ServiceConfig.get(:note_filter, Engram.Search.NoteFilter)

  # The resolver's vaults for the scope `put_vault_filter/3` gives Qdrant.
  defp filter_vaults(user, vault, opts) do
    case vault_scope(vault, opts) do
      {:vault, vault} -> vault
      {:ids, ids} -> user |> Engram.Vaults.list_for_ids(ids) |> Map.values()
      :all -> Engram.Vaults.list_vaults(user)
    end
  end

  # The ranked candidates, not loaded yet (`load_hits/5`).
  #
  # A `:too_wide` search (`within`) post-filters a pool sized by the
  # filter's matching fraction (`oversample/1`, at most 16x); when that
  # leaves the page short while Qdrant had more, it queries ONCE more at 16x,
  # then returns what matched. At most two Qdrant rounds and one query embed
  # (`embed_once/5`), so a search's cost stays bounded. Each post-filtered
  # search counts once in `[:engram, :search, :post_filter]` by rounds and
  # whether the page came back short.
  defp ranked_hits(legs, _user, search_opts, nil, _keep), do: legs.(search_opts)
  defp ranked_hits(legs, _user, search_opts, {:scope, _scope}, _keep), do: legs.(search_opts)

  # `:post_filter`: the hybrid leg reads the legs' notes before fusing them
  # (`scoped_hybrid/5`).
  defp ranked_hits(legs, user, search_opts, within, keep),
    do: post_filtered(legs, user, Keyword.put(search_opts, :post_filter, within), within, keep, 1)

  # A note-scoped search: a hit whose note is outside the scope (a point
  # without `n` let through by `is_empty(n)`) is dropped, from the chunk rows
  # `postgres_hits/2` already read. No extra query.
  defp scoped(candidates, hits, {:scope, scope}) do
    keep? = scope_member(scope)
    Enum.filter(candidates, &keep?.(hits[&1.qdrant_id].note_id))
  end

  defp scoped(candidates, _hits, _within), do: candidates

  # A quoted, note-scoped search checks a fixed number of candidates, so
  # while the `n` backfill runs (`oversample/1`) the points outside the scope
  # go first, by one read of the chunk rows. Backfill done: nothing to read.
  defp in_scope_hits(ranked, user, {:scope, scope} = within) do
    if oversample(within) == 1 do
      ranked
    else
      notes = Engram.Notes.note_ids_by_qdrant_points(user, Enum.map(ranked, & &1.qdrant_id))
      keep? = scope_member(scope)
      Enum.filter(ranked, &keep?.(notes[&1.qdrant_id]))
    end
  end

  defp in_scope_hits(ranked, _user, _within), do: ranked

  # Each point's note (`point_ids`' chunk rows, one batched read) and the
  # notes the filter matches (one bounded `within:` resolve): post-filter
  # cost scales with the candidates, never the scope.
  defp scoped_notes(_user, [], _within), do: {:ok, %{}, MapSet.new()}

  defp scoped_notes(user, point_ids, {vaults, filter, _sample}) do
    notes = Engram.Notes.note_ids_by_qdrant_points(user, point_ids)
    note_ids = notes |> Map.values() |> Enum.uniq()

    with {:ok, {:ids, matched}} <- note_filter().resolve(user, vaults, filter, within: note_ids),
         do: {:ok, notes, MapSet.new(matched)}
  end

  # Whether a note id is inside a resolved `{:ids | :exclude, ids}` scope.
  defp scope_member({kind, ids}) do
    ids = MapSet.new(ids)
    &(MapSet.member?(ids, &1) == (kind == :ids))
  end

  # The notes of `note_ids` (the name leg's, at most 150) the search's
  # filter allows, decided BEFORE fusion: an out-of-scope name hit must not
  # take a page slot from an in-scope Qdrant hit. Same rules as the Qdrant
  # candidates' (`scoped/3`, `within_filter/4`); one bounded resolve
  # for a `:too_wide` filter.
  # No name hit: nothing to resolve (a `within: []` resolve still opens a
  # tenant transaction and walks the folder).
  defp in_scope([], _user, _within), do: []
  defp in_scope(note_ids, _user, nil), do: note_ids
  defp in_scope(note_ids, _user, {:scope, scope}), do: Enum.filter(note_ids, scope_member(scope))

  defp in_scope(note_ids, user, {vaults, filter, _sample}) do
    case note_filter().resolve(user, vaults, filter, within: note_ids) do
      {:ok, {:ids, matched}} -> Enum.filter(note_ids, scope_member({:ids, matched}))
      _ -> []
    end
  end

  defp post_filtered(legs, user, search_opts, within, keep, round) do
    limit = Keyword.fetch!(search_opts, :limit)
    wider = min(keep * @widen_factor, Qdrant.max_page())

    with {:ok, raw} <- legs.(search_opts),
         {:ok, {kept, rowless}} <-
           phase(:post_filter, fn -> within_filter(raw, user, within, keep) end) do
      # A Qdrant page under its limit is all the tenant holds: nothing to widen.
      short? = length(kept) < keep and length(raw) >= limit

      if short? and round == 1 and wider > limit do
        post_filtered(legs, user, Keyword.put(search_opts, :limit, wider), within, keep, 2)
      else
        :telemetry.execute([:engram, :search, :post_filter], %{count: 1}, %{
          rounds: round,
          short: short?
        })

        # Counted from the returned round only: a widened round refetches
        # the first one's points.
        if rowless > 0, do: emit_hit_dropped(:no_chunk_row, rowless, user)

        # Only the survivors are loaded and decrypted, once.
        {:ok, kept}
      end
    end
  end

  # A post-filtered search may query Qdrant twice; the query embed (a paid
  # call) happens once, here, and `query_embedding/3` reuses it.
  defp embed_once(search_opts, nil, _mode, _query, _profile), do: search_opts
  defp embed_once(search_opts, {:scope, _}, _mode, _query, _profile), do: search_opts

  defp embed_once(search_opts, _within, mode, query, profile) when mode in [:vector, :hybrid],
    do: Keyword.put(search_opts, :query_embedding, embed_for_search(query, profile.query_model))

  defp embed_once(search_opts, _within, _mode, _query, _profile), do: search_opts

  defp query_embedding(query, search_opts, profile) do
    Keyword.get_lazy(search_opts, :query_embedding, fn ->
      embed_for_search(query, profile.query_model)
    end)
  end

  # `:too_wide`: keep the candidates whose note the filter matches, the
  # page's `keep` best, and how many points had no chunk row. Notes come
  # from the chunk rows alone (no decrypt); a point with no chunk row is
  # dropped, and `post_filtered/6` counts it as `postgres_hits/2` would.
  #
  # A hybrid candidate already carries its note and scope (`scoped_hybrid/5`
  # read them for its fusion): only the others (another leg's, the name
  # leg's) are read here, so a round reads each point once.
  defp within_filter(candidates, user, within, keep) do
    unread = for c <- candidates, not is_map_key(c, :in_scope), do: c.qdrant_id

    with {:ok, notes, matched} <- scoped_notes(user, unread, within) do
      row? =
        &if is_map_key(&1, :in_scope),
          do: &1.note_id != nil,
          else: is_map_key(notes, &1.qdrant_id)

      keep? = &if is_map_key(&1, :in_scope), do: &1.in_scope, else: notes[&1.qdrant_id] in matched

      rowless = Enum.count(candidates, &(not row?.(&1)))
      kept = for c <- Enum.filter(candidates, keep?), do: Map.drop(c, [:note_id, :in_scope])
      {:ok, {Enum.take(kept, keep), rowless}}
    end
  end

  # The page from the rehydrated pool. Rehydrate comes first: a soft-deleted
  # hit is dropped while the pool can still backfill its slot (dropping after
  # left a page short of `limit`, #1608), and collapse_to_notes keys on the
  # decrypted source_path. Grouped, diversity runs at note granularity.
  defp diversify(live, true = _group?, limit, diversity) do
    notes = collapse_to_notes(live)

    if diversity > 0.0,
      do: {:ok, MMR.rerank(notes, limit, diversity)},
      else: {:ok, notes |> Enum.sort_by(& &1.score, :desc) |> Enum.take(limit)}
  end

  defp diversify(live, false, limit, diversity), do: {:ok, MMR.rerank(live, limit, diversity)}

  # nil → use the profile default; a number is clamped to [0.0, 1.0] and forced
  # to a float (MMR's diversity==0.0 short-circuit relies on a float compare);
  # anything else (defensive) → 0.0 (no diversity).
  defp clamp_diversity(nil, default), do: clamp_diversity(default, 0.0)

  defp clamp_diversity(v, _default) when is_number(v),
    do: v |> max(0.0) |> min(1.0) |> :erlang.float()

  defp clamp_diversity(_other, _default), do: 0.0

  # A user over today's embed ceiling (`Engram.EmbedCeiling`) searches
  # keyword-only: no query embed. Its own counter, not `search_degraded`
  # (which means the embedder failed), and no log per search (the ceiling
  # logs once per user-day).
  defp ceiling_mode(mode, user) when mode in [:vector, :hybrid] do
    if EmbedCeiling.over?(user) do
      :telemetry.execute([:engram, :embed, :ceiling_search], %{count: 1}, %{})
      :keyword
    else
      mode
    end
  end

  defp ceiling_mode(mode, _user), do: mode

  # Vector leg: embed query → dense Qdrant search (existing behavior preserved).
  defp run_legs(:vector, user, query, search_opts, profile) do
    case query_embedding(query, search_opts, profile) do
      {:ok, [vector]} ->
        :ok = Dense4Shadow.sample(vector, nil, search_opts)
        qdrant(user, fn -> Qdrant.search(collection(), vector, search_opts) end)

      {:error, _} = err ->
        embed_failed(err)
    end
  end

  # Keyword leg: HMAC the query tokens → the keyword store. No DEK → empty.
  defp run_legs(:keyword, user, query, search_opts, _profile) do
    case sparse_query(user, query) do
      {:ok, sparse} ->
        qdrant(user, fn -> KeywordStore.search(sparse, search_opts) end)

      :no_vault ->
        {:ok, []}

      {:error, _reason} = key_error ->
        key_error
    end
  end

  # Hybrid: dense + keyword through the keyword store (one Qdrant batch
  # request while the store is colocated), fused by point id. No-DEK or
  # empty-query degrades to vector-only. Embedding failure (backend
  # down/rate-limited) degrades to keyword-only rather than failing a search
  # the keyword leg could still serve, and so does a vector store outage
  # while kwsearch answers (`dense_down/3`). A later round of a search that
  # saw that outage runs keyword-only from the start: no second timeout.
  defp run_legs(:hybrid, user, query, search_opts, profile) do
    if VectorOutage.marked?(search_opts),
      do: run_legs(:keyword, user, query, search_opts, profile),
      else: run_hybrid(user, query, search_opts, profile)
  end

  # similar_to: the source note's stored dense vectors, averaged by Qdrant.
  defp run_legs(:similar, user, {:similar, point_ids}, search_opts, _profile),
    do: qdrant(user, fn -> Qdrant.recommend(collection(), point_ids, search_opts) end)

  # Caller-supplied :mode is external input (MCP/API) — an unknown mode must
  # return an error tuple, not raise FunctionClauseError mid-pipeline.
  defp run_legs(_invalid_mode, _user, _query, _search_opts, _profile),
    do: {:error, :invalid_mode}

  defp run_hybrid(user, query, search_opts, profile) do
    search_opts = Keyword.put(search_opts, :fusion_shape, Fusion.shape(query))

    case query_embedding(query, search_opts, profile) do
      {:ok, [vector]} ->
        case sparse_query(user, query) do
          {:ok, sparse} ->
            :ok = Dense4Shadow.sample(vector, sparse, search_opts)

            result =
              case search_opts[:post_filter] do
                nil ->
                  qdrant(user, fn -> KeywordStore.hybrid_search(vector, sparse, search_opts) end)

                within ->
                  scoped_hybrid(user, vector, sparse, search_opts, within)
              end

            dense_down(result, user, search_opts)

          :no_vault ->
            :ok = Dense4Shadow.sample(vector, nil, search_opts)
            qdrant(user, fn -> Qdrant.search(collection(), vector, search_opts) end)

          {:error, _reason} = key_error ->
            key_error
        end

      {:error, reason} = err ->
        # Embedding backend down/rate-limited: degrade to keyword-only rather
        # than failing a search the keyword leg could still serve.
        #
        # Emit ONLY on the arm that actually degrades. When sparse_query/2
        # returns :no_vault the search hard-FAILS — signalling "degraded to
        # keyword-only" there would conflate real fallbacks with outright
        # failures in engram_prom_ex_search_degraded_total, and show an operator
        # a "degraded" line in Loki for a request that returned an error.
        case sparse_query(user, query) do
          {:ok, sparse} ->
            degraded_to_keyword(user, :embed, reason)
            qdrant(user, fn -> KeywordStore.search(sparse, search_opts) end)

          :no_vault ->
            embed_failed(err)

          {:error, _reason} = key_error ->
            key_error
        end
    end
  end

  # A hybrid search whose vector store is down while kwsearch answered: its
  # keyword hits are the page. They carry no vectors, so MMR keeps their
  # order, and in a post-filtered search no scope, so `within_filter/4`
  # reads it for them as for any other leg.
  defp dense_down({:dense_down, reason, hits}, user, search_opts) do
    VectorOutage.mark(search_opts)
    degraded_to_keyword(user, :dense, reason)
    {:ok, hits}
  end

  defp dense_down(result, _user, _search_opts), do: result

  # A hybrid search answered by its keyword leg alone, because the query
  # embed (`:embed`) or the vector store (`:dense`) failed.
  #
  # This MUST be loud. Degradation is silent by construction: the caller gets
  # a normal 200 with plausible results, so without a signal an operator whose
  # Ollama or vector store is slow or down just gets quietly worse search
  # forever, and in CI the vector leg can vanish suite-wide without a single
  # line in the log. A test asserting semantic behaviour would then pass on
  # the keyword leg and look like proof.
  #
  # Log the BOUNDED label, not the raw reason: on the {status, body} branch
  # that body is the decoded provider response (unbounded and unreviewed) and
  # this ships to Loki + CloudWatch on every degraded search. Leaking it would
  # undercut the point of HMAC'ing folders and tags to keep content out of
  # third-party stores.
  defp degraded_to_keyword(user, cause, reason) do
    {what, reason_label} =
      case cause do
        :embed -> {"query embed failed", :embed_failed_degraded_to_keyword}
        :dense -> {"vector store down", :vector_store_down_degraded_to_keyword}
      end

    label = error_label(reason)

    Logger.warning(
      "Search degraded to keyword-only: #{what}",
      Metadata.with_category(:warning, :search,
        user_id: to_string(user.id),
        reason_label: reason_label,
        reason: label
      )
    )

    :telemetry.execute(
      [:engram, :search, :degraded],
      %{count: 1},
      %{leg: :keyword, cause: cause, reason: label}
    )
  end

  # A post-filtered hybrid search: the legs (one vector-store request, in
  # the gate), then their notes and scope (one chunk read and one bounded
  # `within:` resolve, OUTSIDE the gate), then the fusion over the scope's
  # ranks (`Qdrant.fuse/4` `:scope_first`). Each fused candidate carries its
  # `note_id` and `in_scope`, so `within_filter/4` reads nothing again. The
  # fusion holds the gate only for its vector retrieve (`:with_vector`).
  defp scoped_hybrid(user, vector, sparse, search_opts, within) do
    with {:ok, legs} <-
           qdrant(user, fn -> KeywordStore.hybrid_legs(vector, sparse, search_opts) end),
         points = legs |> List.flatten() |> Enum.map(& &1.qdrant_id) |> Enum.uniq(),
         {:ok, notes, matched} <- scoped_notes(user, points, within) do
      inside = for {p, n} <- notes, n in matched, into: MapSet.new(), do: p
      opts = Keyword.put(search_opts, :scope_first, inside)
      limit = Keyword.fetch!(search_opts, :limit)

      # The vector retrieve (MMR) is a request: in the gate, timed as the
      # hybrid search. Without it the fusion is in memory: neither.
      fused =
        if search_opts[:with_vector],
          do: qdrant(user, fn -> Qdrant.timed_fuse(collection(), legs, limit, opts) end),
          else: Qdrant.fuse(collection(), legs, limit, opts)

      with {:ok, hits} <- fused do
        {:ok,
         Enum.map(hits, fn h ->
           Map.merge(h, %{
             note_id: notes[h.qdrant_id],
             in_scope: MapSet.member?(inside, h.qdrant_id)
           })
         end)}
      end
    end
  end

  # Every Qdrant request of a search holds a slot of `Engram.Search.Gate`
  # (per user, per node) for that request only. The query embed and the
  # Postgres reads around it hold none: a slow embedder must degrade search,
  # never turn it into busy refusals for everyone. A busy refusal costs no
  # budget token (`search/4` charges after the search), though the embed may
  # already have run.
  defp qdrant(user, fun), do: Gate.run(user.id, fn -> Gate.pool_busy(:qdrant, fun) end)

  # One warn line and one counter event per failed request (#2184). A failed
  # search is a 200 to the caller ("Search unavailable."), so without this an
  # outage is invisible in Loki. Bounded fields only: store, reason label,
  # error class and surface, never the query, ids or a response body. Not
  # failures: caller mistakes (`input_error_message/1`), a busy refusal (load
  # shedding `Engram.Search.Gate` already logs and counts) and
  # `:keyword_degraded` (`KeywordStore.Tantivy.fallback/2` already logs it and
  # counts it in `keyword_fallback_total`; counting it here would double-report).
  defp log_failure({:error, :search_busy}, _opts, _started_at), do: :ok
  defp log_failure({:error, :keyword_degraded}, _opts, _started_at), do: :ok

  defp log_failure({:error, reason}, opts, started_at) do
    if input_error_message(reason) == nil do
      store = failure_store(Keyword.fetch!(opts, :mode), reason)
      reason = unwrap_embed(reason)
      label = error_label(reason)

      Logger.warning(
        "search failed",
        Metadata.with_category(:warning, :search,
          store: store,
          reason: label,
          error_class: error_class(reason),
          surface: Keyword.get(opts, :surface),
          duration_ms: System.monotonic_time(:millisecond) - started_at
        )
      )

      :telemetry.execute([:engram, :search, :failed], %{count: 1}, %{store: store, reason: label})
    end

    :ok
  end

  defp log_failure(_result, _opts, _started_at), do: :ok

  # The store the failure came from, by the mode the search ran (after
  # `ceiling_mode/2`). Hybrid reads both legs together, so only a query
  # embed failure names itself.
  defp failure_store(_mode, {:embed, _reason}), do: :embed
  defp failure_store(mode, _reason) when mode in [:vector, :similar], do: :dense
  defp failure_store(:keyword, _reason), do: :sparse
  defp failure_store(_hybrid, _reason), do: :hybrid

  # A query embed failure that ends the search is tagged `{:embed, reason}`
  # where it happens, so `log_failure/3` can tell Voyage from Qdrant; the
  # tag is removed before `search/4` returns, so callers see the raw reason.
  # A busy refusal stays untagged: callers match `{:error, :search_busy}`.
  defp embed_failed({:error, :search_busy} = busy), do: busy
  defp embed_failed({:error, reason}), do: {:error, {:embed, reason}}

  defp unwrap_embed_failure({:error, reason}), do: {:error, unwrap_embed(reason)}
  defp unwrap_embed_failure(result), do: result

  defp unwrap_embed({:embed, reason}), do: reason
  defp unwrap_embed(reason), do: reason

  defp error_class(%mod{}), do: inspect(mod)
  defp error_class({status, _body}) when is_integer(status), do: "http"
  defp error_class(reason) when is_atom(reason), do: "atom"
  defp error_class(reason) when is_tuple(reason), do: "tuple"
  defp error_class(_reason), do: "other"

  # Bounded label for telemetry AND for the degradation log — the raw reason can
  # carry a whole provider response body, and metric tags must stay
  # low-cardinality (see the Search PromEx contract).
  #
  # Transport reasons are NOT always atoms: Mint/Req surface TLS failures as
  # tuples like `{:tls_alert, {:handshake_failure, ~c"..."}}`, and interpolating
  # one raises `Protocol.UndefinedError` (no String.Chars for tuples). That would
  # crash inside the degrade branch and 500 the request — the error handler added
  # to make degradation observable would be the thing defeating degradation. So
  # atoms only for the readable label; anything else collapses to a constant.
  defp error_label(%Req.TransportError{reason: r}) when is_atom(r), do: "transport_#{r}"
  defp error_label(%Req.TransportError{}), do: "transport_other"
  defp error_label({status, _body}) when is_integer(status), do: "http_#{status}"
  defp error_label(reason) when is_atom(reason), do: to_string(reason)
  defp error_label(_), do: "unknown"

  @doc """
  Whether the keyword leg computes IDF over this user's points only (spec
  K4). Off unless `:tenant_idf` is set (default false, `TENANT_IDF`; it
  changes keyword ranking, so it is flipped at v5 go time). Then: Qdrant
  >= 1.19.0 (older servers reject the param) and at least
  `ServiceConfig.get(:tenant_idf_min_points, 1_000)` points, below which a
  per-tenant N is noise.

  Neither input is read per search. The version is cached 5 minutes,
  unreadable included (as unknown, so < 1.19, with one warning per probe);
  the count 10 minutes per user. A failed count falls back to global IDF.
  """
  @spec tenant_idf?(map()) :: boolean()
  def tenant_idf?(user) do
    Engram.ServiceConfig.get(:tenant_idf, false) == true and
      tenant_idf_version?() and
      tenant_points(user) >= Engram.ServiceConfig.get(:tenant_idf_min_points, 1_000)
  end

  defp tenant_idf_version? do
    version =
      Engram.Cache.fetch(:tenant_idf_version, Qdrant.base_url(), fn ->
        case Qdrant.cached_server_version() do
          %Version{} = v ->
            v

          nil ->
            Logger.warning("tenant idf: qdrant version unknown, using global idf")
            :unknown
        end
      end)

    match?(%Version{}, version) and Version.compare(version, "1.19.0") != :lt
  end

  # ponytail: nothing evicts this on re-index; the count only feeds a
  # threshold, so up to 10 minutes stale is fine. Evict from the indexing
  # commit if the threshold ever needs to be exact.
  @doc "The account's points (at most 10 minutes old), or 0 when they could not be counted."
  @spec tenant_points(%{:id => term(), optional(atom()) => term()}) :: non_neg_integer()
  def tenant_points(user) do
    Engram.Cache.fetch(:tenant_points, user.id, fn ->
      Engram.Indexing.point_count(user.id)
    end)
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error, MatchError] ->
      Logger.warning("tenant idf: point count failed, using global idf",
        reason: Metadata.safe_reason(e)
      )

      0
  end

  defp sparse_query(user, query) do
    case Engram.Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        language = detect_query_language(query)

        case KeywordIndex.module().encode_query(query, filter_key, language) do
          %{indices: []} ->
            :no_vault

          sparse ->
            {:ok,
             Engram.KeywordStore.Tantivy.with_query_pairs(sparse, query, filter_key, language)}
        end

      {:error, :no_dek} ->
        :no_vault

      {:error, _reason} = err ->
        err
    end
  end

  defp detect_query_language(query), do: Engram.KeywordIndex.LangDetect.for_query(query)

  # A concrete vault narrows to one id; `vault_ids` narrows to a set (a
  # multi-vault OAuth grant or a subset-restricted API key); neither means an
  # unfiltered cross-vault search over everything the user owns.
  #
  # Fail-closed note: an empty `vault_ids` list never reaches this function —
  # `search/4`'s `vault_ids_present?` guard refuses the request before
  # `do_search_instrumented`/`do_search` runs, so no Qdrant query is ever
  # built for it. The `ids != []` clause below is what's left over from that
  # guard (a non-empty list narrows; anything else — including omitted
  # `vault_ids` — keeps the existing unfiltered cross-vault behavior), not a
  # second place that decides "empty means unfiltered."
  defp put_vault_filter(search_opts, vault, opts) do
    case vault_scope(vault, opts) do
      {:vault, vault} -> Keyword.put(search_opts, :vault_id, to_string(vault.id))
      {:ids, ids} -> Keyword.put(search_opts, :vault_id, Enum.map(ids, &to_string/1))
      :all -> search_opts
    end
  end

  # The one place a search's vault scope is decided: one vault, a set of
  # vault ids, or every vault of the user.
  defp vault_scope(%Engram.Vaults.Vault{} = vault, _opts), do: {:vault, vault}

  defp vault_scope(nil, opts) do
    case Keyword.get(opts, :vault_ids) do
      ids when is_list(ids) and ids != [] -> {:ids, ids}
      _ -> :all
    end
  end

  # ONE query for every candidate's chunk row
  # (vault, text, heading) and note display fields, keyed by point id. The
  # vault comes from the row, not the payload (Task 15.7: Qdrant no longer
  # returns `vault_id`).
  #
  # - No row: a stale point. Qdrant is written before the rows commit, so
  #   every edit opens a short window, and a crash leaves one until
  #   OrphanSweep reaps it. Dropped and counted (`no_chunk_row`), debug log.
  # - Soft-deleted note: dropped (#1608), as rehydrate does.
  # - Text or note row that does not decrypt: dropped and counted under its
  #   own reason. If that leaves nothing, the search fails `:decrypt_failed`
  #   (a DEK or KMS outage), as the payload decrypt always has, rather than
  #   answering an empty page.
  defp postgres_hits(candidates, user),
    do: phase(:note_fetch, fn -> do_postgres_hits(candidates, user) end)

  defp do_postgres_hits(candidates, user) do
    ids = Enum.map(candidates, & &1[:qdrant_id])
    # The denominator of the hits_dropped / text_missing ratio alert.
    :telemetry.execute([:engram, :search, :hits], %{count: length(ids)}, %{})

    with {:ok, hits} <- Engram.Notes.search_hits_by_qdrant_points(user, ids) do
      {kept, dropped} =
        Enum.reduce(candidates, {[], %{}}, fn c, {kept, dropped} ->
          case Map.get(hits, c[:qdrant_id]) do
            %{vault_id: vault_id} -> {[Map.put(c, :vault_id, vault_id) | kept], dropped}
            nil -> {kept, bump(dropped, :no_chunk_row)}
            :deleted -> {kept, dropped}
            undecryptable -> {kept, bump(dropped, undecryptable)}
          end
        end)

      for {reason, count} <- dropped, do: emit_hit_dropped(reason, count, user)

      undecryptable? =
        Map.has_key?(dropped, :text_undecryptable) or Map.has_key?(dropped, :note_undecryptable)

      if kept == [] and undecryptable?,
        do: {:error, :decrypt_failed},
        else: {:ok, {Enum.reverse(kept), hits}}
    end
  end

  defp bump(counts, reason), do: Map.update(counts, reason, 1, &(&1 + 1))

  # The ranked query fetches no payload; the hits
  # whose chunk row has no text (rows written before the text columns) get
  # their payload text keys here, in one retrieve of just those points (none
  # when every row has its text). A point deleted since the query is dropped
  # and counted (`point_gone`), as main never returned it. A failed retrieve
  # fails the search, as a failed query does, except a vector store outage in
  # a keyword or hybrid search (`VectorOutage`): the page stays, and its hits
  # with no row text come back with an empty one (`text_missing`). So does a hit
  # whose row says it has no point (`no_point`): it is not gone.
  defp payload_fallback(candidates, hits, user, search_opts) do
    needs? = fn hit -> is_nil(hit.text) and not is_map_key(hit, :no_point) end

    case for(c <- candidates, needs?.(hits[c.qdrant_id]), do: c.qdrant_id) do
      [] ->
        {:ok, candidates}

      ids ->
        if VectorOutage.marked?(search_opts),
          do: {:ok, candidates},
          else:
            candidates |> merge_fallback(ids, user) |> without_payload(candidates, search_opts)
    end
  end

  defp without_payload({:error, reason} = error, candidates, search_opts) do
    if search_opts[:vector_outage] != nil and VectorOutage.outage?(reason) do
      VectorOutage.mark(search_opts)

      Logger.warning(
        "search hits without their payload text: vector store down",
        Metadata.with_category(:warning, :search, reason: error_label(reason))
      )

      {:ok, candidates}
    else
      error
    end
  end

  defp without_payload(result, _candidates, _search_opts), do: result

  defp merge_fallback(candidates, ids, user) do
    keys = Qdrant.fallback_payload()

    with {:ok, points} <-
           qdrant(user, fn -> Qdrant.retrieve(collection(), ids, with_payload: keys) end) do
      by_id = Map.new(points, &{&1.qdrant_id, &1})
      wanted = MapSet.new(ids)

      {gone, kept} =
        Enum.split_with(
          candidates,
          &(&1.qdrant_id in wanted and not is_map_key(by_id, &1.qdrant_id))
        )

      if gone != [], do: emit_hit_dropped(:point_gone, length(gone), user)
      {:ok, Enum.map(kept, &Map.merge(Map.get(by_id, &1.qdrant_id, %{}), &1))}
    end
  end

  # One counter for every reason (`engram_prom_ex_search_hits_dropped_total`).
  # The orphan windows (a stale point, a point deleted mid-search) are
  # expected on every edit, so they log at debug; the others are real faults.
  defp emit_hit_dropped(reason, count, user) do
    :telemetry.execute([:engram, :search, :hit_dropped], %{count: count}, %{reason: reason})

    meta =
      Metadata.with_category(:warning, :search, user_id: user.id, reason: reason, count: count)

    case reason do
      :no_chunk_row -> Logger.debug("search dropped #{count} hit(s): no chunk row", meta)
      :point_gone -> Logger.debug("search dropped #{count} hit(s): point gone", meta)
      _ -> Logger.warning("search dropped #{count} hit(s): #{reason}", meta)
    end
  end

  # Postgres text first; a row written before the text columns falls back to
  # the payload (v3/v4 points); a row with neither keeps its hit, with empty
  # text, counted as `text_missing` (the title and path still show).
  #
  # The vault check the payload decrypt applies (`decrypt_one/4`) applies
  # here first, to every hit: a hit whose row vault is not an active vault of
  # this search (soft-deleted, or not asked for) is dropped (`vault_inactive`).
  defp decrypt_candidates(candidates, user, vaults_by_id, hits) do
    {candidates, inactive} = Enum.split_with(candidates, &Map.has_key?(vaults_by_id, &1.vault_id))
    if inactive != [], do: emit_hit_dropped(:vault_inactive, length(inactive), user)

    {from_payload, rest} =
      Enum.split_with(
        candidates,
        &(is_nil(hits[&1.qdrant_id].text) and Map.has_key?(&1, :text_nonce))
      )

    payload =
      Engram.Crypto.decrypt_qdrant_candidates(from_payload, user, vaults_by_id, collection())

    by_id =
      case payload do
        {:ok, decrypted} -> Map.new(decrypted, &{&1.qdrant_id, &1})
        {:error, _} -> %{}
      end

    # A fallback hit the payload decrypt did not return is gone from the
    # page, whether the whole batch errored or one point failed.
    lost = length(from_payload) - map_size(by_id)
    if lost > 0, do: emit_hit_dropped(:payload_undecryptable, lost, user)

    missing = Enum.count(rest, &is_nil(hits[&1.qdrant_id].text))

    if missing > 0,
      do: :telemetry.execute([:engram, :search, :text_missing], %{count: missing}, %{})

    result =
      Enum.flat_map(candidates, fn c ->
        case hits[c.qdrant_id] do
          %{text: nil} when is_map_key(c, :text_nonce) ->
            List.wrap(by_id[c.qdrant_id])

          %{text: text, heading_path: heading} ->
            [
              c
              |> Map.drop([:title, :text_nonce, :title_nonce, :heading_path_nonce])
              |> Map.merge(%{text: text || "", heading_path: heading})
            ]
        end
      end)

    case {result, payload} do
      {[], {:error, _} = err} -> err
      _ -> {:ok, result}
    end
  end

  # Single-vault search: return the passed-in vault directly — no extra DB query.
  # Cross-vault search (vault=nil): batch-load only the vaults referenced by candidates.
  defp load_candidate_vaults(_user, %Engram.Vaults.Vault{id: id} = v, _candidates),
    do: %{to_string(id) => v}

  defp load_candidate_vaults(user, nil, candidates) do
    vault_ids =
      candidates
      |> Enum.map(&Map.get(&1, :vault_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Engram.Vaults.list_for_ids(user, vault_ids)
  end

  # #590: Qdrant payloads no longer carry plaintext source_path/tags. Refill
  # them, and the title, on the final (post-rerank) result set from the
  # encrypted `notes` rows, keyed by qdrant_point_id. The title in the payload
  # goes stale on rename (a rename writes no payload), so the row wins. Candidates whose note row is missing keep
  # whatever the payload provided (nil), rather than dropping the hit. A hit
  # whose note is soft-deleted IS dropped: its points outlive the delete until
  # DeleteNoteIndex succeeds, and they must not answer searches meanwhile
  # (#1608).
  #
  # The fields were already loaded with the text (`postgres_hits/2`), so this
  # is a lookup, not a second query.
  defp rehydrate_display_fields(results, fields_by_qid) do
    Enum.flat_map(results, fn result ->
      case Map.get(fields_by_qid, Map.get(result, :qdrant_id)) do
        %{source_path: source_path, title: title, tags: tags} = fields ->
          [
            result
            |> Map.put(:source_path, source_path)
            |> Map.put(:title, title)
            |> Map.put(:tags, tags)
            |> Map.put(:note_id, fields[:note_id])
            |> Map.put(:chunker_version, fields[:chunker_version])
          ]

        :deleted ->
          []

        nil ->
          [result]
      end
    end)
  end

  @doc false
  # Collapse ranked chunks to one representative per {vault_id, source_path}.
  # The representative carries the highest-scoring chunk's score/vector/display
  # fields; match_count is the number of chunks for that note in the input.
  #
  # A chunk with no source_path is dropped: rehydrate found no chunk row for
  # its point. Expected briefly after a write, because commit_index upserts
  # Qdrant BEFORE inserting the rows (so a failure leaves reapable stray points,
  # never a row naming a missing point). One event per search with the count,
  # so a window that stops being brief shows up on a dashboard instead of as
  # silently missing results.
  def collapse_to_notes(chunks) do
    {orphans, live} = Enum.split_with(chunks, &is_nil(Map.get(&1, :source_path)))

    if orphans != [] do
      :telemetry.execute(
        [:engram, :search, :hit_dropped],
        %{count: length(orphans)},
        %{reason: :no_chunk_row}
      )
    end

    live
    |> Enum.group_by(&{Map.get(&1, :vault_id), Map.fetch!(&1, :source_path)})
    |> Enum.map(fn {{vault_id, path}, group} ->
      best = Enum.max_by(group, & &1.score)

      %{
        source_path: path,
        vault_id: vault_id,
        # The hit's note row id, from rehydration (nil for a payload-only hit).
        note_id: Map.get(best, :note_id),
        title: Map.get(best, :title),
        heading_path: Map.get(best, :heading_path),
        text: Map.get(best, :text),
        # For `window_text/2`, which drops it.
        chunker_version: Map.get(best, :chunker_version),
        score: best.score,
        vector: note_vector(group, best),
        match_count: length(group)
      }
    end)
  end

  # The note's direction for the diversity pass: its best chunk's vector, or
  # its best dense chunk's when the best hit is sparse-only (frontmatter, data).
  defp note_vector(group, best) do
    case Map.get(best, :vector) do
      nil ->
        group
        |> Enum.filter(&Map.get(&1, :vector))
        |> Enum.max_by(& &1.score, fn -> %{} end)
        |> Map.get(:vector)

      vector ->
        vector
    end
  end
end
