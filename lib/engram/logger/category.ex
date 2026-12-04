defmodule Engram.Logger.Category do
  @moduledoc """
  Single source of truth for log `category` atoms and the Loki sink-routing
  decision. The design spec lives in the Engram vault
  (`50 Engineering/_Superpowers Specs/`, logging taxonomy redesign, 2026-06-23).

  Routing rule (sink model A): CloudWatch gets everything (Fluent Bit `Match *`);
  Loki keeps a line iff `loki_ship?/2` is true — all warnings/errors, plus
  `info` for the high-value categories below. `debug` never ships to Loki.
  """

  @type t ::
          :http
          | :sync
          | :search
          | :auth
          | :billing
          | :crypto
          | :lifecycle
          | :oban
          | :oban_retry
          | :boot
          | :data
          | :websocket
          | :client

  @categories [
    :http,
    :sync,
    :search,
    :auth,
    :billing,
    :crypto,
    :lifecycle,
    :oban,
    # A failed Oban attempt that will be retried. Its own category, not :oban:
    # the prod Loki rule `oban-discard` (engram-infra grafana_alerts.tf) fires
    # on ANY `metadata_category="oban"` warning and reads as "a job was
    # discarded". Retries are not discards. Warning-only, so it ships to Loki
    # by level and stays off `@info_to_loki`.
    :oban_retry,
    :boot,
    :data,
    :websocket,
    :client
  ]

  # info lines from these categories are state changes worth keeping in Loki.
  # :websocket (connection lifecycle) is low-volume + high-value. :client is
  # NOT here: re-emitted plugin info would flood Loki; verbose client entries
  # opt in per-entry via Metadata.ship_to_loki/1 (see Logs.insert_logs) — NOT
  # by setting loki_ship alone, which nothing downstream reads.
  #
  # NOTE: this list and the config's category regex are not the same set —
  # :websocket ships here and is absent there, so :info + :websocket does not
  # actually reach Loki today. Tracked separately; do not "fix" it by widening
  # a routing rule without deciding the volume.
  @info_to_loki [:billing, :crypto, :lifecycle, :oban, :boot, :websocket]

  @spec all() :: [t(), ...]
  def all, do: @categories

  @spec valid?(atom()) :: boolean()
  def valid?(category), do: category in @categories

  @spec loki_ship?(Logger.level(), atom()) :: boolean()
  def loki_ship?(level, _category)
      when level in [:warning, :error, :critical, :alert, :emergency],
      do: true

  # :notice too: the Fluent Bit category rule has no severity guard, and its
  # severity rule skips :notice, so only the category can ship one.
  def loki_ship?(level, category) when level in [:info, :notice],
    do: category in @info_to_loki

  def loki_ship?(_level, _category), do: false

  # The string Fluent Bit matches for the per-entry override
  # (`$metadata['ship'] ^loki$` in engram-infra envs/prod/fluent-bit/firelens.conf).
  @ship_marker "loki"

  @doc "The `:ship` metadata value that forces one entry to Loki."
  @spec ship_marker() :: String.t()
  def ship_marker, do: @ship_marker

  @doc """
  Whether a log event with this level and metadata reaches Loki: the category
  rule (`loki_ship?/2`) or the per-entry override `Metadata.ship_to_loki/1`
  writes. `Engram.Logger.ShipFilter` drops everything else before it is
  formatted, so this is both the shipping rule and the drop rule.

  A superset of the Fluent Bit rules, never a subset: `:info` + `:websocket`
  passes here and is not routed to Loki there (see `@info_to_loki`). Keeping
  extra lines costs bytes; dropping a shipped one would lose a Loki line.
  """
  @spec ships?(Logger.level(), map()) :: boolean()
  def ships?(level, %{} = meta),
    do: loki_ship?(level, Map.get(meta, :category)) or Map.get(meta, :ship) == @ship_marker
end
