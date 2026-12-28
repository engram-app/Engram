defmodule Engram.Embedders.Voyage do
  @moduledoc """
  Voyage AI embedder adapter. Calls the Voyage AI REST API via Req.
  Reads config: VOYAGE_API_KEY, EMBED_MODEL (default voyage-4-large).

  Client-side rate limiting is split by `purpose` (`:query` vs `:index`) so a
  bulk indexing burst cannot starve synchronous user search. Callers should
  pass `purpose: :query` for search/RAG paths; everything else (EmbedNote
  worker, parity validation, future batch jobs) is treated as `:index`.

  ## Telemetry

    * `[:engram, :voyage, :embed, :start | :stop | :exception]` — request
      span. Stop metadata: `%{status: ..., purpose: ..., model: ...}`.
    * `[:engram, :voyage, :embed, :tokens]` — emitted on a successful 200
      response when the Voyage payload includes `usage.total_tokens`.
      Measurements: `%{total_tokens: pos_integer()}`. Metadata:
      `%{purpose: :index | :query, model: String.t(), tier: :free | :paid |
      :none, trigger: atom() (`UsageLabels`), actor: :mcp | :plugin | :web |
      :rest | :system | :none, merged: boolean() | :none}` (`tier`, `trigger`,
      `actor`, `merged` from `Engram.Embedders.UsageLabels`). Drives the
      `engram_prom_ex_voyage_embed_tokens_total` sum metric used by the
      Grafana cost / tokens-per-minute panels. Voyage publishes no usage
      API, so this is the only telemetry path for billing reconciliation.
    * `[:engram, :voyage, :embed, :tokens_per_chunk]` — same moment and
      metadata; `%{tokens: integer}`, the request's tokens divided by its
      texts.
    * `[:engram, :embed, :client_rate_limited]` — synthetic-429s emitted
      when the in-process Hammer throttle fast-fails a request before
      reaching Voyage.
  """

  @behaviour Engram.Embedder

  alias Engram.Embedders.UsageLabels
  alias Engram.ServiceConfig

  require OpenTelemetry.Tracer, as: Tracer

  # Compile-time gate: the test-only `:voyage_throttle_key` config override
  # (used to give async test cases unique bucket keys) must be structurally
  # absent in non-test builds. Mirrors `EngramWeb.Plugs.RateLimit`'s
  # `@is_test_build` pattern at lib/engram_web/plugs/rate_limit.ex:11-12.
  @build_env Application.compile_env(:engram, :env, :prod)
  @is_test_build @build_env == :test

  @default_url "https://api.voyageai.com"
  @default_model "voyage-4-large"

  @doc "The model used when `EMBED_MODEL` is unset (`Engram.Indexing.embed_model/0`)."
  def default_model, do: @default_model

  @impl true
  def model_info do
    %{
      model: ServiceConfig.get(:embed_model, @default_model),
      dimensions: ServiceConfig.get(:embed_dims, 1024)
    }
  end

  @impl true
  def embed_texts(texts) when is_list(texts), do: embed_texts(texts, [])

  @impl true
  def embed_texts(texts, opts) when is_list(texts) do
    purpose = Keyword.get(opts, :purpose, :index)
    model = resolve_model(opts)

    # Span tracks every request reaching the network OR fast-failing the
    # client-side throttle. The synthetic-429 path emits its own
    # `[:engram, :embed, :client_rate_limited]` counter (handled by the
    # PromEx Voyage plugin); here we still flag it `status: :throttled` so
    # the Voyage `embed_total` rate isn't dragged down by silent drops.
    :telemetry.span(
      [:engram, :voyage, :embed],
      %{purpose: purpose, model: model, text_count: length(texts)},
      fn ->
        result =
          with :ok <- throttle_check(opts) do
            do_embed_texts(texts, opts)
          end

        {result, %{purpose: purpose, model: model, status: status_label(result)}}
      end
    )
  end

  defp resolve_model(opts),
    do: Keyword.get(opts, :model, ServiceConfig.get(:embed_model, @default_model))

  defp status_label({:ok, _}), do: :ok
  defp status_label({:error, {429, %{"detail" => "client_rate_limited"}}}), do: :throttled

  defp status_label({:error, {:permanent, _}}), do: :client_error

  defp status_label({:error, {status, _}}) when is_integer(status) and status >= 500,
    do: :server_error

  defp status_label({:error, {status, _}}) when is_integer(status), do: :client_error
  defp status_label({:error, _}), do: :error

  @doc """
  Default Req options per embed purpose.

  `:query` backs synchronous user search — the request process is pinned
  for the whole call, so a Voyage brownout must fail fast (one attempt,
  short timeout) instead of holding searches for up to ~2 minutes. It gets
  one immediate retry, only for a connection that failed before any response
  (see `retry_query?/2`): worst case about 10 s, if the close lands late in
  the first attempt.
  `:index` runs in Oban workers where patient retries are the right call.
  Explicit caller opts always win over these defaults.
  """
  @spec request_defaults(atom()) :: keyword()
  def request_defaults(:query),
    do: [receive_timeout: 5_000, retry: &__MODULE__.retry_query?/2, max_retries: 1]

  # A maintenance pass re-embeds unchanged content at our cost. A receive
  # timeout may still have been billed, so a retry can pay twice (H6).
  def request_defaults(:maintenance),
    do: [receive_timeout: 30_000, retry: &__MODULE__.retry_maintenance?/2]

  def request_defaults(_purpose), do: [receive_timeout: 30_000, retry: :transient, max_retries: 3]

  @doc """
  Req `retry` for `:maintenance`: only what provably never reached the model,
  a 429 or a refused connection. Never a timeout or a 5xx.
  """
  @spec retry_maintenance?(Req.Request.t(), Req.Response.t() | Exception.t()) :: boolean()
  def retry_maintenance?(_request, %Req.Response{status: 429}), do: true
  def retry_maintenance?(_request, %Req.TransportError{reason: :econnrefused}), do: true
  def retry_maintenance?(_request, _response_or_exception), do: false

  @doc """
  Req `retry` for `:query`: retry at once, with no delay, a connection that
  failed before any response. A pooled keep-alive socket can be closed by
  Voyage just as we send on it (the close and the request cross on the wire),
  which fails the request with `:closed`; a fresh connection succeeds. Never a
  timeout (the model may be working, a retry doubles the user's wait), a 429
  or a 5xx.

  Costs: a close that arrives late (after Voyage read the request) can mean
  one duplicate, billed query embed, and the retry can add up to one more
  5 s receive timeout. Emits `[:engram, :voyage, :embed, :retry]` so rescued
  searches are visible.
  """
  @spec retry_query?(Req.Request.t(), Req.Response.t() | Exception.t()) ::
          false | {:delay, 0}
  def retry_query?(request, %Req.TransportError{reason: reason})
      when reason in [:closed, :econnrefused] do
    model =
      case Req.Request.get_option(request, :json) do
        %{model: model} -> model
        _ -> resolve_model([])
      end

    :telemetry.execute([:engram, :voyage, :embed, :retry], %{count: 1}, %{
      purpose: :query,
      model: model,
      reason: reason
    })

    {:delay, 0}
  end

  def retry_query?(_request, _response_or_exception), do: false

  defp do_embed_texts(texts, opts) do
    url = ServiceConfig.get(:voyage_url, @default_url)
    model = resolve_model(opts)

    api_key =
      ServiceConfig.get(:voyage_api_key) ||
        raise "VOYAGE_API_KEY not configured (set VOYAGE_API_KEY env var)"

    {req_opts, _} = Keyword.split(opts, [:retry, :max_retries, :receive_timeout])
    purpose = Keyword.get(opts, :purpose, :index)

    body =
      %{
        # The texts alone: `retry_query?/2` reads the model from this map.
        input: Engram.Json.fragment(texts),
        model: model,
        # #1614: Voyage prepends its retrieval prompts only when told which
        # side an input is on, and its docs say not to omit this for
        # retrieval. Vectors with and without it are compatible, so the
        # existing index needs no re-embed.
        input_type: input_type(purpose),
        # Voyage defaults this to true and silently embeds a prefix of an
        # over-length input. False turns that into a 400 we can park.
        truncation: false
      }
      |> maybe_put_output_dimension()
      |> maybe_put_packed_encoding(purpose)

    # The span carries the purpose only: never the texts.
    result =
      Tracer.with_span "voyage.embed", %{
        attributes: %{"engram.embed.purpose" => to_string(purpose)}
      } do
        Req.post(
          "#{url}/v1/embeddings",
          [
            json: body,
            headers: [{"authorization", "Bearer #{api_key}"}]
          ] ++ Keyword.merge(request_defaults(purpose), req_opts)
        )
        |> Engram.Observability.Otel.mark_http_result()
      end

    case result do
      {:ok, %{status: 200, body: %{"data" => data} = body}} ->
        vectors = Enum.map(data, &decode_embedding(&1["embedding"]))
        emit_token_telemetry(body, Keyword.get(opts, :purpose, :index), model, length(texts))
        {:ok, vectors}

      {:ok, %{status: 400, body: body}} ->
        if context_window_error?(body),
          do: {:error, {:permanent, :input_too_long}},
          else: {:error, {400, body}}

      {:ok, %{status: status, body: body}} ->
        {:error, {status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Voyage's 400 for `truncation: false`: "... does not fit into the model's
  # context window of 32000 tokens".
  defp context_window_error?(%{"detail" => detail}), do: context_window_error?(detail)
  defp context_window_error?(detail) when is_binary(detail), do: detail =~ "context window"
  defp context_window_error?(_body), do: false

  # Indexing asks for base64: each vector arrives as packed little-endian
  # float32 (a NumPy float32 buffer), ~3x smaller than JSON numbers and with no
  # float parsing. Engram.Indexing holds vectors packed until the Qdrant upsert
  # anyway. Search keeps float lists, which go straight into the Qdrant query.
  defp maybe_put_packed_encoding(body, :query), do: body
  defp maybe_put_packed_encoding(body, _purpose), do: Map.put(body, :encoding_format, "base64")

  # A list still decodes as a list: a proxy or stub that ignores
  # `encoding_format` keeps working, and Indexing packs lists itself.
  defp decode_embedding(b64) when is_binary(b64), do: Engram.Native.decode64!(b64)
  defp decode_embedding(list) when is_list(list), do: list

  defp input_type(:query), do: "query"
  defp input_type(_purpose), do: "document"

  # Sent ONLY when an operator set EMBED_DIMS. Without it Voyage returns its
  # default width, which is what an unconfigured deployment already stores, and
  # the older models (voyage-2, voyage-law-2, ...) reject the field outright —
  # sending an unasked-for 1024 would 400 every embed for a self-hoster on one.
  # A deployment that moves off the default sets EMBED_DIMS and gets it.
  defp maybe_put_output_dimension(body) do
    case ServiceConfig.get(:embed_dims) do
      nil -> body
      dims -> Map.put(body, :output_dimension, dims)
    end
  end

  # Voyage's `/v1/embeddings` 200 response always carries a `usage` object
  # with `total_tokens`. The field is the only billing-relevant signal — no
  # public usage API exists — so we lift it into a telemetry event for the
  # PromEx `tokens_total` sum metric. Absence-of-event is the contract when
  # the field is missing: a future endpoint shape change should not surface
  # as silently-zero tokens.
  # `model` prices the tokens (the v5 rebuild ledger, `Engram.EmbedModels`).
  defp emit_token_telemetry(%{"usage" => %{"total_tokens" => total}}, purpose, model, texts)
       when is_integer(total) do
    %{tier: tier, trigger: trigger, actor: actor, merged: merged} = UsageLabels.current()

    meta = %{
      purpose: purpose,
      model: model,
      tier: tier,
      trigger: trigger,
      actor: actor,
      merged: merged
    }

    :telemetry.execute([:engram, :voyage, :embed, :tokens], %{total_tokens: total}, meta)

    # Batch-averaged tokens per chunk (mean over this request's texts; Voyage
    # reports only the request total, so per-chunk values are not available).
    if texts > 0 do
      :telemetry.execute(
        [:engram, :voyage, :embed, :tokens_per_chunk],
        %{tokens: div(total, texts)},
        meta
      )
    end

    :ok
  end

  defp emit_token_telemetry(_body, _purpose, _model, _texts), do: :ok

  # Client-side rate limit. Enabled when `:voyage_rpm` is set (env: VOYAGE_RPM).
  # When the bucket is empty we synthesize the same `{:error, {429, body}}`
  # shape Voyage returns on a real rate-limit response, so callers (notably
  # `Engram.Workers.EmbedNote`) handle both paths identically — the
  # snooze-on-429 logic fires for either case.
  #
  # `retry_after_ms` is included for the synthetic path. Voyage's REAL 429
  # response signals retry hints via the `Retry-After` HTTP header (in
  # seconds), NOT a JSON body field. Callers reading `body["retry_after_ms"]`
  # work only against the synthetic path; for real 429s, read the header.
  #
  # Bucket is partitioned by `purpose` (`:query` vs `:index`, default
  # `:index`) so a bulk indexing burst cannot exhaust the budget used by
  # synchronous user search. Each gets its own bucket and its own RPM
  # allowance: `:engram, :voyage_query_rpm` falls back to `:voyage_rpm`
  # when unset, so operators can flip on the split without re-tuning.
  defp throttle_check(opts) do
    purpose = Keyword.get(opts, :purpose, :index)

    case rpm_for(purpose) do
      nil ->
        :ok

      rpm when is_integer(rpm) and rpm > 0 ->
        key = bucket_key(purpose)

        # NOTE: under the clustered :distributed_ets limiter this global Voyage RPM
        # throttle is eventually consistent, so the cluster can briefly exceed the cap
        # during PubSub propagation / new-node warmup / netsplit. Accepted: the 60s
        # window dwarfs ms-scale propagation, and Voyage 429s are handled downstream.
        # Follow-up tracks tightening this if it bites (see issue).
        case EngramWeb.RateLimiter.hit(key, 60_000, rpm, :voyage_embed) do
          {:allow, _count} ->
            :ok

          {:deny, retry_after_ms} ->
            :telemetry.execute(
              [:engram, :embed, :client_rate_limited],
              %{count: 1, retry_after_ms: retry_after_ms},
              %{rpm: rpm, purpose: purpose, model: resolve_model(opts)}
            )

            {:error,
             {429, %{"detail" => "client_rate_limited", "retry_after_ms" => retry_after_ms}}}
        end
    end
  end

  defp rpm_for(:query) do
    ServiceConfig.get(:voyage_query_rpm) || ServiceConfig.get(:voyage_rpm)
  end

  defp rpm_for(_), do: ServiceConfig.get(:voyage_rpm)

  # In test builds the bucket key honors `:voyage_throttle_key` (resolved
  # per-process via ServiceConfig) so async test cases can use per-test keys and
  # avoid collisions on the shared ETS limiter table. In non-test builds the
  # override is structurally absent — operators cannot point a prod node at an
  # arbitrary bucket key.
  if @is_test_build do
    defp bucket_key(purpose) do
      base = ServiceConfig.get(:voyage_throttle_key, "voyage_embed")
      "#{base}:#{purpose}"
    end
  else
    defp bucket_key(purpose), do: "voyage_embed:#{purpose}"
  end
end
