defmodule Engram.Workers.AnalyticsEventsPrune do
  @moduledoc """
  Hourly retention sweep for `analytics_events`: rows older than two years
  are deleted in bounded batches, so each run deletes about an hour's worth.
  Idempotent. `analytics_events` has no RLS, so it runs without a tenant.

  The high-volume raw events (`@raw_events`: tool calls, token issues and
  `surface_active`, about 60% of rows) keep 90 days (scale audit F1, D4);
  every other event keeps two years. `surface_active_rollup` keeps the
  per-day counts past 90 days. The `*_rollup` events are NOT a summary of the
  raw ones, only the counts no later raw event carried (`Analytics.Folds`),
  so tool volumes older than 90 days survive only in `user_daily_metrics`
  (`mcp_tool_calls`, written from raw + rollup), and Insights reads tool
  events no further back than `raw_retention_days/0`. Each event is its own
  ordered index scan on `(event, inserted_at)`, stopping at the batch;
  together they share `Engram.Maintenance.Prune`'s per-run cap, on top of
  the two-year sweep's own. The `analytics_raw_retention` flag (flags-only,
  default on) set to `false` leaves them on the two-year rule.

  Also the daily snapshots (`Engram.Insights.Snapshot`), one row per user or
  vault per day: 90 days raw (D4). Each day is folded into its month
  (`user_monthly_metrics`, `vault_monthly_metrics`) in the same transaction
  that deletes it, so the totals outlive the raw rows and a retry never
  double-counts. One day per transaction, and at most `@metrics_days` days a
  run per table (the backlog drains over runs). With the flag off they keep
  the old windows (user 730 days, vault 180) and nothing is folded.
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
  @metrics_legacy_days %{UserDailyMetric => 730, VaultDailyMetric => 180}
  @metrics_days 31
  @raw_retention_days 90
  @raw_events ~w(mcp_tool_called mcp_oauth_token_issued surface_active)
  @batch 5_000

  @doc false
  def batch, do: @batch

  @doc "Days the high-volume raw events are kept (Insights clamps tool reads to it)."
  def raw_retention_days, do: @raw_retention_days

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    cutoff = DateTime.add(DateTime.utc_now(), -@retention_days, :day)
    n = Prune.batched(&delete_batch(cutoff, &1), @batch) + prune_raw()
    metrics = Enum.sum(for schema <- [UserDailyMetric, VaultDailyMetric], do: prune_days(schema))

    Logger.info(
      "analytics_events_prune deleted=#{n} metrics_deleted=#{metrics}",
      Metadata.with_category(:info, :oban, [])
    )

    {:ok, n}
  end

  @doc false
  # Raw events past 90 days, at most `max_batches` batches across the events
  # (at least one each); 0 when the flag is off.
  def prune_raw(max_batches \\ Prune.max_batches()) do
    if ServiceConfig.get(:analytics_raw_retention, true) == false do
      0
    else
      cutoff = DateTime.add(DateTime.utc_now(), -@raw_retention_days, :day)
      per_event = max(1, div(max_batches, length(@raw_events)))

      Enum.sum(
        for event <- @raw_events,
            do: Prune.batched(&delete_raw_batch(event, cutoff, &1), @batch, per_event)
      )
    end
  end

  defp prune_days(schema) do
    raw? = ServiceConfig.get(:analytics_raw_retention, true) != false
    days = if raw?, do: @raw_retention_days, else: Map.fetch!(@metrics_legacy_days, schema)
    cutoff = Date.add(Date.utc_today(), -days)

    from(m in schema, where: m.date < ^cutoff, distinct: true, select: m.date, order_by: m.date)
    |> limit(^@metrics_days)
    |> Repo.all()
    |> Enum.reduce(0, fn date, acc ->
      {:ok, n} =
        Repo.transaction(fn ->
          if raw?, do: :ok = fold_day(schema, date)
          {n, _} = Repo.delete_all(from(m in schema, where: m.date == ^date))
          n
        end)

      acc + n
    end)
  end

  # One day into its month. Additive columns accumulate; the state columns
  # take the latest day's values (`last_date`), so replaying an older day
  # after a newer one cannot move them back.
  defp fold_day(UserDailyMetric, date) do
    Repo.query!(
      """
      INSERT INTO user_monthly_metrics AS r
        (user_id, month, days, searches, mcp_tool_calls, web_edit_days, last_date, plan,
         subscription_status, vault_count, notes, note_bytes, attachments, attachment_bytes)
      SELECT user_id, date_trunc('month', date)::date, 1, searches, mcp_tool_calls,
             CASE WHEN web_edited THEN 1 ELSE 0 END, date, plan, subscription_status,
             vault_count, notes, note_bytes, attachments, attachment_bytes
      FROM user_daily_metrics WHERE date = $1
      ON CONFLICT (user_id, month) DO UPDATE SET
        days = r.days + 1,
        searches = r.searches + EXCLUDED.searches,
        web_edit_days = r.web_edit_days + EXCLUDED.web_edit_days,
        mcp_tool_calls = COALESCE((
          SELECT jsonb_object_agg(k, v) FROM (
            SELECT k, sum(v::bigint) AS v FROM (
              SELECT * FROM jsonb_each_text(r.mcp_tool_calls)
              UNION ALL SELECT * FROM jsonb_each_text(EXCLUDED.mcp_tool_calls)
            ) t(k, v) GROUP BY k
          ) s), '{}'::jsonb),
        plan = CASE WHEN EXCLUDED.last_date >= r.last_date THEN EXCLUDED.plan ELSE r.plan END,
        subscription_status = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.subscription_status ELSE r.subscription_status END,
        vault_count = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.vault_count ELSE r.vault_count END,
        notes = CASE WHEN EXCLUDED.last_date >= r.last_date THEN EXCLUDED.notes ELSE r.notes END,
        note_bytes = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.note_bytes ELSE r.note_bytes END,
        attachments = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.attachments ELSE r.attachments END,
        attachment_bytes = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.attachment_bytes ELSE r.attachment_bytes END,
        last_date = GREATEST(r.last_date, EXCLUDED.last_date),
        updated_at = now()
      """,
      [date]
    )

    :ok
  end

  defp fold_day(VaultDailyMetric, date) do
    Repo.query!(
      """
      INSERT INTO vault_monthly_metrics AS r
        (vault_id, month, user_id, days, last_date, notes, note_bytes, attachments,
         attachment_bytes, folders, links, tags)
      SELECT vault_id, date_trunc('month', date)::date, user_id, 1, date, notes, note_bytes,
             attachments, attachment_bytes, folders, links, tags
      FROM vault_daily_metrics WHERE date = $1
      ON CONFLICT (vault_id, month) DO UPDATE SET
        days = r.days + 1,
        notes = CASE WHEN EXCLUDED.last_date >= r.last_date THEN EXCLUDED.notes ELSE r.notes END,
        note_bytes = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.note_bytes ELSE r.note_bytes END,
        attachments = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.attachments ELSE r.attachments END,
        attachment_bytes = CASE WHEN EXCLUDED.last_date >= r.last_date
          THEN EXCLUDED.attachment_bytes ELSE r.attachment_bytes END,
        folders = CASE WHEN EXCLUDED.last_date >= r.last_date THEN EXCLUDED.folders ELSE r.folders END,
        links = CASE WHEN EXCLUDED.last_date >= r.last_date THEN EXCLUDED.links ELSE r.links END,
        tags = CASE WHEN EXCLUDED.last_date >= r.last_date THEN EXCLUDED.tags ELSE r.tags END,
        last_date = GREATEST(r.last_date, EXCLUDED.last_date),
        updated_at = now()
      """,
      [date]
    )

    :ok
  end

  # The LIMIT stays a literal (`@batch`, not the loop's argument): a bound
  # LIMIT flips the cron's generic plan off the BRIN (`Engram.Maintenance.Prune`,
  # PrunePlansTest).
  defp delete_batch(cutoff, _batch) do
    ids = from(e in Event, where: e.inserted_at < ^cutoff, select: e.id, limit: @batch)
    {n, _} = Repo.delete_all(from(e in Event, where: e.id in subquery(ids)))
    n
  end

  # One clause per event so the event is a literal, like the LIMIT: an
  # ordered index scan of `(event, inserted_at)` that stops at the batch once
  # the backlog outgrows it. An `IN` list planned as a bitmap, which reads
  # every entry past the cutoff before the LIMIT applies (PrunePlansTest).
  for event <- @raw_events do
    defp delete_raw_batch(unquote(event), cutoff, _batch) do
      ids =
        from(e in Event,
          where: e.event == unquote(event) and e.inserted_at < ^cutoff,
          order_by: e.inserted_at,
          select: e.id,
          limit: @batch
        )

      # `= ANY(ARRAY(...))`: an InitPlan run once, then primary-key probes
      # (as in `DataMigrations.NoteSplit`); an `IN` semi-join can hash-join
      # a seq scan of the whole table.
      {n, _} =
        Repo.delete_all(
          from(e in Event, where: fragment("? = ANY(ARRAY(?))", e.id, subquery(ids)))
        )

      n
    end
  end
end
