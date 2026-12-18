defmodule Engram.PromEx.Voyage do
  @moduledoc """
  PromEx plugin for the Voyage AI embedding client (`Engram.Embedders.Voyage`).

  Subscribes to telemetry events emitted by the Voyage adapter:

    * `[:engram, :voyage, :embed, :start]`
    * `[:engram, :voyage, :embed, :stop]` — `%{duration: native}`, metadata
      `%{status: :ok | :error, purpose: :index | :query}`
    * `[:engram, :voyage, :embed, :tokens]` — `%{total_tokens: integer}`,
      metadata `%{purpose: :index | :query}`. Only emitted on a successful
      200 with `usage.total_tokens` present in the Voyage payload.
    * `[:engram, :voyage, :embed, :retry]` — `%{count: 1}`, metadata
      `%{purpose: :query, model: String.t(), reason: :closed | :econnrefused}`, once per
      in-call retry (`Voyage.retry_query?/2`).

  Metrics:

    * `engram_prom_ex_voyage_embed_duration_milliseconds` — distribution,
      tags `[:status, :purpose, :model]`. Buckets tuned to observed Voyage latency
      (~100ms-3s).
    * `engram_prom_ex_voyage_embed_total` — counter (one per request); the
      `:status` tag lets `rate({status="error"}) / rate(*)` derive the
      error rate.
    * `engram_prom_ex_voyage_client_rate_limited_total` — counter for the
      synthetic-429 path (`[:engram, :embed, :client_rate_limited]`,
      already emitted by the adapter), tagged by `:purpose`, `:model`.
    * `engram_prom_ex_voyage_embed_retry_total` — counter of in-call retries
      of a connection that failed before any response, tagged by `:purpose`,
      `:model`, `:reason`. Each is a search rescued from keyword-only (or a retry that
      also failed: compare with `embed_total{status="error"}`).
    * `engram_prom_ex_voyage_embed_tokens_per_chunk` — histogram of tokens
      per chunk, batch-averaged, one observation per request (`tokens /
      texts`), tags `[:purpose, :model]`.
    * `engram_prom_ex_voyage_embed_tokens_total` — sum of `total_tokens`
      per request, tagged by `:purpose`, `:model`, `:tier` (`free | paid |
      none`) and `:trigger` (`edit | rebuild | upgrade | retry | reconcile |
      none`; `none` = outside an indexing pass, e.g. search queries). Drives
      the Grafana tokens/min + estimated-cost panels (the dashboard prices
      each `model` series at its own per-1M-token list price: Free docs embed
      on voyage-4-lite, paid docs and every query on voyage-4-large). Existing `sum by
      (purpose)` queries keep working: the added labels only split series.
      NOT per-tenant — see `Engram.UsageMeters` for tenant-attributed token
      accounting.

  Cardinality contract: only bounded labels (`status`, `purpose`, `reason`, `tier`,
  `trigger`, and `model`: operator-configured model names, a handful). NEVER
  add `user_id`, `vault_id`, or any per-tenant identifier — Voyage RPS ×
  user count would explode the time series.
  """

  use PromEx.Plugin

  alias Engram.PromEx.Buckets

  @embed_stop_event [:engram, :voyage, :embed, :stop]
  @embed_tokens_event [:engram, :voyage, :embed, :tokens]
  @tokens_per_chunk_event [:engram, :voyage, :embed, :tokens_per_chunk]
  @client_rate_limited_event [:engram, :embed, :client_rate_limited]
  @embed_retry_event [:engram, :voyage, :embed, :retry]

  @impl true
  def event_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :voyage)

    Event.build(
      :engram_voyage_event_metrics,
      [
        distribution(
          metric_prefix ++ [:embed, :duration, :milliseconds],
          event_name: @embed_stop_event,
          measurement: :duration,
          description: "Voyage embedding request latency.",
          reporter_options: Buckets.opts(Engram.PromEx.Voyage.EmbedDurationBuckets),
          tags: [:status, :purpose, :model],
          unit: {:native, :millisecond}
        ),
        counter(
          metric_prefix ++ [:embed, :total],
          event_name: @embed_stop_event,
          description: "Voyage embedding requests by status + purpose + model.",
          tags: [:status, :purpose, :model]
        ),
        counter(
          metric_prefix ++ [:client_rate_limited, :total],
          event_name: @client_rate_limited_event,
          description:
            "Synthetic 429s from the local Hammer throttle — purpose-tagged for tuning :voyage_rpm vs :voyage_query_rpm.",
          tags: [:purpose, :model]
        ),
        counter(
          metric_prefix ++ [:embed, :retry, :total],
          event_name: @embed_retry_event,
          description:
            "Voyage embed requests retried in-call after the connection failed before any response.",
          tags: [:purpose, :model, :reason]
        ),
        sum(
          metric_prefix ++ [:embed, :tokens, :total],
          event_name: @embed_tokens_event,
          measurement: :total_tokens,
          description:
            "Voyage embedding tokens billed, summed per request. Drives tokens/min and estimated-cost dashboard panels. Not per-tenant — see Engram.UsageMeters.",
          tags: [:purpose, :model, :tier, :trigger, :actor, :merged]
        ),
        distribution(
          metric_prefix ++ [:embed, :tokens_per_chunk],
          event_name: @tokens_per_chunk_event,
          measurement: :tokens,
          description:
            "Batch-averaged tokens per chunk (request tokens / texts), one observation per embed request.",
          reporter_options: Buckets.opts(Engram.PromEx.Voyage.TokensPerChunkBuckets),
          tags: [:purpose, :model]
        )
      ]
    )
  end
end

defmodule Engram.PromEx.Voyage.EmbedDurationBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [50, 100, 250, 500, 1_000, 2_000, 3_000, 5_000, 10_000]
end

defmodule Engram.PromEx.Voyage.TokensPerChunkBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [25, 50, 100, 200, 400, 800, 1_600, 3_200, 8_000]
end
