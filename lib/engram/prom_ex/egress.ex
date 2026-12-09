defmodule Engram.PromEx.Egress do
  @moduledoc """
  PromEx plugin for reply bytes (`EngramWeb.EgressMeter`) and heavy-account
  reports (`Engram.Abuse.OriginStats.flush/2`).

  Metrics:

    * `engram_prom_ex_egress_bytes_total{surface}`: reply bytes as written,
      after any compression (what leaves the origin).
    * `engram_prom_ex_egress_body_bytes_total{surface}`: the same replies
      uncompressed. The gap between the two is what compression saved.
    * `engram_prom_ex_egress_heavy_accounts_total{class}`: one per account
      client class passing a multiple of the daily byte threshold. The
      account itself is only in the `egress_heavy_account` log line, by HMAC.

  Cardinality contract: `surface` is `mcp | api | obsidian_sync | web | anon`,
  `class` is an `Engram.Abuse.OriginClassifier` class (8 values). NEVER add
  a user or account id: per-account bytes live in `client_origin_stats`.
  """

  use PromEx.Plugin

  @response [:engram, :egress, :response]
  @heavy [:engram, :egress, :heavy_account]

  @impl true
  def event_metrics(opts) do
    prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :egress)

    Event.build(:engram_egress_event_metrics, [
      sum(prefix ++ [:bytes, :total],
        event_name: @response,
        measurement: :bytes,
        description: "HTTP reply bytes as written (after compression), by surface.",
        tags: [:surface]
      ),
      sum(prefix ++ [:body_bytes, :total],
        event_name: @response,
        measurement: :body_bytes,
        description: "HTTP reply bytes before compression, by surface.",
        tags: [:surface]
      ),
      counter(prefix ++ [:heavy_accounts, :total],
        event_name: @heavy,
        description:
          "Account client classes passing a multiple of the daily reply-byte threshold.",
        tags: [:class]
      )
    ])
  end
end
