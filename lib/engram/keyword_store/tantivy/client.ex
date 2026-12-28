defmodule Engram.KeywordStore.Tantivy.Client do
  @moduledoc """
  HTTPS client of the kwsearch service (`native/kwsearch`).

  Config (`:engram, :kwsearch`, from env in `config/runtime.exs`):

    * `:url` - `https://host:port`
    * `:cacerts` - DER CA certificates from `KWSEARCH_CA_PEM` (inline PEM);
      win over `:ca_file`
    * `:ca_file` - CA bundle the listener's certificate must chain to
      (security F6: `verify: :verify_peer`, never plain HTTP in prod)
    * `:token_keys` - `[current, next]` HMAC keys; requests are signed with
      the first (`Engram.KeywordStore.Tantivy.Token`)
    * `:timeout_ms` - receive timeout of a search (default 1000)

  The tenant goes in the signed token only: the body carries terms, the
  generation, the limit and the note id lists, which go compact (base64 of
  the raw 16-byte ids, roadmap P2 task 4e). Errors come back as bounded
  reasons; a response body is never returned or logged (F15).
  """

  alias Engram.KeywordStore.Tantivy.Gens
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.KeywordStore.Tantivy.Token
  alias Engram.Logger.Metadata
  alias Engram.ServiceConfig

  @spec search(String.t(), [String.t()], [non_neg_integer()], keyword()) ::
          {:ok, [%{qdrant_id: String.t(), score: float()}]} | {:error, term()}
  def search(user_id, vault_ids, terms, search_opts) do
    with {:ok, gen} <- Gens.search_gen(),
         {:ok, req} <- req() do
      body =
        %{gen: gen, terms: terms, limit: Keyword.get(search_opts, :limit, 5)}
        |> Map.merge(Ranking.pair_fields(Keyword.get(search_opts, :pairs), gen))
        |> Map.merge(Ranking.field_params(gen))
        |> put_scope(Keyword.get(search_opts, :note_scope))

      token = Token.search(user_id, vault_ids, signing_key())

      req
      |> Req.post(url: "/search", json: Engram.Json.fragment(body), auth: {:bearer, token})
      |> hits()
    end
  end

  @doc """
  The bounded label of a search error (`Metadata.safe_reason`, never a
  response body): the `reason` of the live fallback counter
  (`Engram.KeywordStore.Tantivy`) and of the breaker
  (`Engram.KeywordStore.Tantivy.Breaker`), one vocabulary.
  """
  @spec reason_label(term()) :: String.t()
  def reason_label({:kwsearch_status, status}), do: "status_#{status}"
  def reason_label({:kwsearch_transport, mod}), do: Metadata.safe_reason(mod)
  def reason_label(:breaker_open), do: "breaker_open"
  def reason_label(reason), do: Metadata.safe_reason(reason)

  defp hits(response) do
    case response do
      {:ok, %Req.Response{status: 200, body: %{"hits" => hits}}} when is_list(hits) ->
        parse_hits(hits, [])

      {:ok, %Req.Response{status: 200}} ->
        {:error, :kwsearch_bad_body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:kwsearch_status, status}}

      # Slower than `:timeout_ms`: the same `:timeout` the hybrid leg's Task
      # timeout reports, so one fallback reason label covers a slow kwsearch.
      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :timeout}

      {:error, %{__exception__: true} = e} ->
        {:error, {:kwsearch_transport, e.__struct__}}
    end
  end

  # A 200 that is not `[[id, score], ...]` is a bounded error, never a raise:
  # it keeps its own `kwsearch_bad_body` label, not the leg task's crash.
  defp parse_hits([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_hits([[id, score] | rest], acc) when is_binary(id) and is_number(score),
    do: parse_hits(rest, [%{qdrant_id: id, score: score / 1} | acc])

  defp parse_hits(_bad, _acc), do: {:error, :kwsearch_bad_body}

  @doc "The highest `(xid, seq)` every shard has applied and committed."
  @spec cursor() :: {:ok, {non_neg_integer(), integer()}} | {:error, term()}
  def cursor do
    case state() do
      {:ok, %{"xid" => xid, "seq" => seq}} when is_binary(xid) and is_integer(seq) ->
        {:ok, {String.to_integer(xid), seq}}

      {:ok, _} ->
        {:error, :kwsearch_bad_body}

      error ->
        error
    end
  end

  @doc """
  Generation `gen`'s epoch and whether it is still rebuilding (a new
  generation, or one after a feed gap): the reconcile's full-load target.
  `{:error, :kwsearch_no_gen}` when kwsearch does not hold `gen`. A
  kwsearch from before per-generation epochs reports gen 1 only, at the
  top level.
  """
  @spec epoch(pos_integer()) ::
          {:ok, %{id: String.t(), rebuilding: boolean()}} | {:error, term()}
  def epoch(gen \\ 1) do
    case state() do
      {:ok, %{"gens" => %{} = gens}} ->
        case Map.get(gens, to_string(gen)) do
          nil -> {:error, :kwsearch_no_gen}
          e -> parse_epoch(e)
        end

      {:ok, e} when gen == 1 ->
        parse_epoch(e)

      {:ok, _} ->
        {:error, :kwsearch_no_gen}

      error ->
        error
    end
  end

  defp parse_epoch(%{"epoch" => id, "rebuilding" => rebuilding})
       when is_binary(id) and is_boolean(rebuilding),
       do: {:ok, %{id: id, rebuilding: rebuilding}}

  defp parse_epoch(_), do: {:error, :kwsearch_bad_body}

  defp state do
    with :ok <- configured(),
         {:ok, req} <- req() do
      req |> Req.get(url: "/cursor", auth: {:bearer, Token.ops(signing_key())}) |> body()
    end
  end

  @doc """
  One user's bulk batch (`Engram.KeywordStore.Tantivy.Bulk`): `age_ms` is
  how long ago (this node's monotonic clock) the rows were read under their
  note locks; kwsearch refuses a batch older than an hour
  (`{:error, {:kwsearch_status, 409}}`).
  """
  @spec bulk(String.t(), non_neg_integer(), [map()], pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def bulk(user_id, age_ms, notes, gen \\ 1) do
    with :ok <- configured(),
         {:ok, req} <- req() do
      req
      |> Req.post(
        url: "/bulk",
        json: Engram.Json.fragment(%{gen: gen, age_ms: age_ms, notes: notes}),
        auth: {:bearer, Token.bulk(user_id, signing_key())},
        receive_timeout: 60_000
      )
      |> body()
    end
  end

  @doc """
  One page of the user's indexed notes: `[{note_id, vault_id, doc_count,
  digest}]` by note id, after `after_id` and up to `until_id` (inclusive;
  nil: no bound). `digest` is the note's point digest
  (`Engram.KeywordStore.Tantivy.Digest`), nil from a kwsearch that predates
  it.
  """
  @spec notes(String.t(), String.t() | nil, String.t() | nil, pos_integer(), pos_integer()) ::
          {:ok, [{String.t(), String.t(), non_neg_integer(), non_neg_integer() | nil}]}
          | {:error, term()}
  def notes(user_id, after_id, until_id, limit, gen \\ 1) do
    body =
      %{gen: gen, after: after_id, until: until_id, limit: limit}
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    with :ok <- configured(),
         {:ok, req} <- req(),
         {:ok, %{"notes" => notes}} <-
           req
           |> Req.post(
             url: "/notes",
             json: body,
             auth: {:bearer, Token.bulk(user_id, signing_key())},
             receive_timeout: 30_000
           )
           |> body() do
      listed(notes, [])
    else
      {:ok, _} -> {:error, :kwsearch_bad_body}
      error -> error
    end
  end

  # Every entry or none: a malformed one is a bad body, never dropped (a
  # dropped note would read as missing from kwsearch and be repushed).
  defp listed([], acc), do: {:ok, Enum.reverse(acc)}
  defp listed([[n, v, c] | rest], acc), do: listed(rest, [{n, v, c, nil} | acc])

  defp listed([[n, v, c, d] | rest], acc) when is_integer(d),
    do: listed(rest, [{n, v, c, d} | acc])

  defp listed(_bad, _acc), do: {:error, :kwsearch_bad_body}

  @doc """
  The user's doc count and point digest over every note kwsearch holds
  (`Engram.KeywordStore.Tantivy.Digest`). `{:error, {:kwsearch_status,
  404}}` from a kwsearch that predates it.
  """
  @spec digest(String.t(), pos_integer()) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | {:error, term()}
  def digest(user_id, gen \\ 1) do
    with :ok <- configured(),
         {:ok, req} <- req(),
         {:ok, %{"docs" => docs, "sum" => sum}} when is_integer(docs) and is_integer(sum) <-
           req
           |> Req.post(
             url: "/digest",
             json: %{gen: gen},
             auth: {:bearer, Token.bulk(user_id, signing_key())},
             receive_timeout: 30_000
           )
           |> body() do
      {:ok, {docs, sum}}
    else
      {:ok, _} -> {:error, :kwsearch_bad_body}
      error -> error
    end
  end

  @doc "Tells kwsearch every user of `gen` is loaded for `epoch` (it may then serve it)."
  @spec rebuilt(String.t(), pos_integer()) :: :ok | {:error, term()}
  def rebuilt(epoch, gen \\ 1) do
    with :ok <- configured(),
         {:ok, req} <- req(),
         {:ok, _} <-
           req
           |> Req.post(
             url: "/rebuilt",
             json: %{gen: gen, epoch: epoch},
             auth: {:bearer, Token.ops(signing_key())}
           )
           |> body(),
         do: :ok
  end

  # A 200's decoded body; any other status or a transport error as a
  # bounded reason (never the body, F15).
  defp body(response) do
    case response do
      {:ok, %Req.Response{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:kwsearch_status, status}}

      {:error, %{__exception__: true} = e} ->
        {:error, {:kwsearch_transport, e.__struct__}}
    end
  end

  # Raw 16-byte ids, base64: 219 KB vs 400 KB of JSON strings at 10,240 ids.
  @doc false
  def encode_ids(ids),
    do: ids |> Enum.map(&raw_uuid/1) |> IO.iodata_to_binary() |> Base.encode64()

  defp put_scope(body, {:ids, ids}), do: Map.put(body, :include_b64, encode_ids(ids))
  defp put_scope(body, {:exclude, ids}), do: Map.put(body, :exclude_b64, encode_ids(ids))
  defp put_scope(body, _none), do: body

  defp raw_uuid(<<_::128>> = raw), do: raw
  defp raw_uuid(id), do: Ecto.UUID.dump!(to_string(id))

  defp config, do: ServiceConfig.get(:kwsearch, [])

  # The trim also runs after the feed is rolled back, when kwsearch may no
  # longer be configured at all.
  defp configured do
    cfg = config()

    if Keyword.has_key?(cfg, :url) and Keyword.get(cfg, :token_keys, []) != [],
      do: :ok,
      else: {:error, :kwsearch_not_configured}
  end

  defp signing_key do
    case Keyword.get(config(), :token_keys, []) do
      [key | _] when is_binary(key) and key != "" -> key
      _ -> raise ArgumentError, "kwsearch :token_keys is not configured"
    end
  end

  # Plain HTTP only where `:allow_http` says so (the test stub): the hop
  # carries the signed token, query dims and hit ids (security F6).
  defp req do
    cfg = config()
    url = Keyword.fetch!(cfg, :url)

    if URI.parse(url).scheme == "https" or Keyword.get(cfg, :allow_http, false),
      do: {:ok, build_req(cfg)},
      else: {:error, :kwsearch_plain_http}
  end

  defp build_req(cfg) do
    Req.new(
      base_url: Keyword.fetch!(cfg, :url),
      receive_timeout: Keyword.get(cfg, :timeout_ms, 1_000),
      retry: false,
      connect_options: connect_options(cfg)
    )
    |> Req.merge(ServiceConfig.get(:kwsearch_req_options, []))
  end

  @doc false
  # Public for its test. Inline `:cacerts` (from `KWSEARCH_CA_PEM`) win
  # over `:ca_file`; with neither, the default trust store. The TCP connect
  # gets the same bound as the receive: a stopped host answers no SYN, and
  # Req's 30 s default would hold a keyword-mode search (and its pool slot)
  # that long.
  def connect_options(cfg) do
    [protocols: [:http1], timeout: Keyword.get(cfg, :timeout_ms, 1_000)] ++ trust_options(cfg)
  end

  defp trust_options(cfg) do
    trust =
      case {Keyword.get(cfg, :cacerts), Keyword.get(cfg, :ca_file)} do
        {[_ | _] = ders, _} -> [cacerts: ders]
        {_, nil} -> nil
        {_, ca} -> [cacertfile: ca]
      end

    if trust do
      [
        transport_opts:
          [
            verify: :verify_peer,
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ]
          ] ++ trust
      ]
    else
      []
    end
  end
end
