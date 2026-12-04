defmodule Engram.Logger.ShipFilter do
  @moduledoc """
  Drops log events that would never reach Loki before the stdout handler
  formats them.

  In prod the `:default` handler JSON-encodes every `:info`+ event and writes
  it to stdout; Fluent Bit then copies only the `Category.ships?/2` subset to
  Loki. Measured 2026-12-04 (Fluent Bit output counters, 24h, web): 350k lines
  written, 39k shipped. About 81% of the written lines were the successful
  request line from `EngramWeb.RequestLogger` (info, category `:http`).

  The unshipped lines are NOT discarded downstream today: Fluent Bit also
  archives every line to CloudWatch (`/ecs/engram-saas-prod`, 30 day
  retention). Turning this filter on removes them from that archive too, so it
  is opt-in: `LOG_DROP_UNSHIPPED=true` (config `:engram, :drop_unshipped_logs`).
  Self-host has no Loki and keeps every line by default.

  A HANDLER filter on `:default`, not a primary filter: primary filters gate
  every handler, and the Sentry handler must keep seeing what it sees today.

  `:debug` events always pass. The prod level is `:info`, so a debug event only
  reaches a handler when an operator turned a module up with
  `Engram.Logger.DebugToggle`, and that output is the point of the toggle.
  """

  alias Engram.Logger.Category

  @filter_id :engram_ship_filter

  @doc "Install on `handler_id` when `:drop_unshipped_logs` is set; else no-op."
  @spec maybe_install(atom()) :: :ok | {:error, term()}
  def maybe_install(handler_id \\ :default) do
    if Application.get_env(:engram, :drop_unshipped_logs, false),
      do: install(handler_id),
      else: :ok
  end

  @doc "Install on `handler_id`. Idempotent."
  @spec install(atom()) :: :ok | {:error, term()}
  def install(handler_id) do
    _ = :logger.remove_handler_filter(handler_id, @filter_id)
    :logger.add_handler_filter(handler_id, @filter_id, {&__MODULE__.filter/2, []})
  end

  @doc false
  def filter(%{level: :debug} = event, _arg), do: event

  def filter(%{level: level, meta: meta} = event, _arg) do
    if Category.ships?(level, meta), do: event, else: :stop
  end
end
