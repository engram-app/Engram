defmodule Engram.Workers.AnalyticsEventsPrune do
  @moduledoc """
  Hourly retention sweep for `analytics_events`: rows older than two years
  are deleted in bounded batches, so each run deletes about an hour's worth.
  Idempotent. `analytics_events` has no RLS, so it runs without a tenant.

  The high-volume raw events (`@raw_events`, about 40% of rows) keep 90 days
  (scale audit F1): their `*_rollup` events and every funnel and signup
  event (`surface_active` included: the funnel's day-2/day-7 return and the
  retention report read it per signup cohort) keep two years. Paced like the
  two-year sweep (`Engram.Maintenance.Prune`), on the `(event, inserted_at)`
  index. The `analytics_raw_retention` flag (flags-only, default on) set to
  `false` leaves them on the two-year rule.

  Also the daily snapshots (`Engram.Insights.Snapshot`), one row per user or
  vault per day, retained as long as their readers look back: user metrics
  two years (the longest operator report window, `Insights.window_days/1`),
  vault metrics 180 days (the reports read the last 30, the per-user page
  the default 180-day window). One day per statement, so a run deletes about
  a day's rows.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  import Ecto.Query

  alias Engram.Analytics.Event
  alias Engram.Insights.{UserDailyMetric, VaultDailyMetric}
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Prune
  alias Engram.Repo
  alias Engram.ServiceConfig

  require Logger

  @retention_days 730
  @metrics_retention [{UserDailyMetric, 730}, {VaultDailyMetric, 180}]
  @raw_retention_days 90
  @raw_events ~w(mcp_tool_called mcp_oauth_token_issued)
  @batch 5_000

  @doc false
  def batch, do: @batch

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    cutoff = DateTime.add(DateTime.utc_now(), -@retention_days, :day)
    n = Prune.batched(&delete_batch(cutoff, &1), @batch) + prune_raw()
    metrics = Enum.sum(for {schema, days} <- @metrics_retention, do: prune_days(schema, days))

    Logger.info(
      "analytics_events_prune deleted=#{n} metrics_deleted=#{metrics}",
      Metadata.with_category(:info, :oban, [])
    )

    {:ok, n}
  end

  @doc false
  # Raw events past 90 days, at most `max_batches` batches; 0 when the flag is off.
  def prune_raw(max_batches \\ Prune.max_batches()) do
    if ServiceConfig.get(:analytics_raw_retention, true) == false do
      0
    else
      cutoff = DateTime.add(DateTime.utc_now(), -@raw_retention_days, :day)
      Prune.batched(&delete_raw_batch(cutoff, &1), @batch, max_batches)
    end
  end

  defp prune_days(schema, days) do
    cutoff = Date.add(Date.utc_today(), -days)

    from(m in schema, where: m.date < ^cutoff, distinct: true, select: m.date)
    |> Repo.all()
    |> Enum.reduce(0, fn date, acc ->
      {n, _} = Repo.delete_all(from(m in schema, where: m.date == ^date))
      acc + n
    end)
  end

  # The LIMIT stays a literal (`@batch`, not the loop's argument): a bound
  # LIMIT flips the cron's generic plan off the BRIN (`Engram.Maintenance.Prune`,
  # PrunePlansTest).
  defp delete_batch(cutoff, _batch) do
    ids = from(e in Event, where: e.inserted_at < ^cutoff, select: e.id, limit: @batch)
    {n, _} = Repo.delete_all(from(e in Event, where: e.id in subquery(ids)))
    n
  end

  # `event IN (literals)`, LIMIT literal: one `(event, inserted_at)` range scan per event.
  defp delete_raw_batch(cutoff, _batch) do
    ids =
      from(e in Event,
        where: e.event in @raw_events and e.inserted_at < ^cutoff,
        select: e.id,
        limit: @batch
      )

    {n, _} = Repo.delete_all(from(e in Event, where: e.id in subquery(ids)))
    n
  end
end
