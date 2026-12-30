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
  events and `surface_active` no further back than `raw_retention_days/0`
  (older day-N returns and retention weeks read unknown). Each event is its own
  ordered index scan on `(event, inserted_at)`, stopping at the batch;
  together they share `Engram.Maintenance.Prune`'s per-run cap, on top of
  the two-year sweep's own. The `analytics_raw_retention` flag (flags-only,
  default on) set to `false` leaves them on the two-year rule.

  Also the daily snapshots (`Engram.Insights.Snapshot`), one row per user or
  vault per day: 90 days raw (D4). Each row is folded into its month
  (`user_monthly_metrics`, `vault_monthly_metrics`) by the same statement
  that deletes it, so the totals outlive the raw rows and a retry or an
  overlapping run never double-counts. Oldest first, `@metrics_batch` rows a
  statement, at most `Prune.max_batches/0` statements a run per table (the
  backlog drains over runs). With the flag off they keep the old windows
  (user 730 days, vault 180) and nothing is folded. A row of a user who opted
  out of analytics is deleted without being folded: their monthly totals went
  with the objection (`Accounts.set_analytics_opt_out/1`) and must not return.

  Last, the account access events (`Engram.SecurityEvents.prune/0`), 90 days.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  import Ecto.Query

  alias Engram.Analytics.Event
  alias Engram.Insights.{UserDailyMetric, VaultDailyMetric}
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Prune
  alias Engram.Repo
  alias Engram.SecurityEvents
  alias Engram.ServiceConfig

  require Logger

  @retention_days 730
  @metrics_legacy_days %{UserDailyMetric => 730, VaultDailyMetric => 180}
  @metrics_batch 5_000
  @user_state ~w(plan subscription_status vault_count notes note_bytes attachments attachment_bytes)
  @vault_state ~w(notes note_bytes attachments attachment_bytes folders links tags)
  @raw_retention_days 90
  @raw_events ~w(mcp_tool_called mcp_oauth_token_issued surface_active)
  @batch 5_000

  @doc false
  def batch, do: @batch

  @doc "The high-volume raw event names (the partition job puts them in each month's raw leaf)."
  def raw_events, do: @raw_events

  @doc "Days the high-volume raw events are kept (Insights clamps its raw reads to it)."
  def raw_retention_days, do: @raw_retention_days

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    cutoff = DateTime.add(DateTime.utc_now(), -@retention_days, :day)
    n = Prune.batched(&delete_batch(cutoff, &1), @batch) + prune_raw()
    metrics = Enum.sum(for schema <- [UserDailyMetric, VaultDailyMetric], do: prune_days(schema))

    security = SecurityEvents.prune()

    Logger.info(
      "analytics_events_prune deleted=#{n} metrics_deleted=#{metrics} security_deleted=#{security}",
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

  # One table's days past retention, in `Prune.batched` batches: each
  # statement deletes the oldest `@metrics_batch` rows and, with the flag on,
  # folds exactly the rows it deleted (`RETURNING`) into their months. Fold
  # and delete are one statement, so a retry or an overlapping run cannot
  # fold a row twice: a second DELETE of the same row returns nothing.
  defp prune_days(schema) do
    raw? = ServiceConfig.get(:analytics_raw_retention, true) != false
    days = if raw?, do: @raw_retention_days, else: Map.fetch!(@metrics_legacy_days, schema)
    cutoff = Date.add(Date.utc_today(), -days)
    Prune.batched(&fold_batch(schema, raw?, cutoff, &1), @metrics_batch)
  end

  # The LIMIT is a literal (see `delete_batch/2`); `date` is indexed, so the
  # inner scan is ordered and stops at the batch. `ctid = ANY(ARRAY(...))`
  # deletes by tuple id (a TID scan), as no index leads with `date` and the
  # primary key. Nothing updates a row this old, so a stale ctid cannot occur.
  @user_batch """
  WITH d AS (
    DELETE FROM user_daily_metrics WHERE ctid = ANY(ARRAY(
      SELECT ctid FROM user_daily_metrics WHERE date < $1 ORDER BY date LIMIT #{@metrics_batch}))
    RETURNING *
  )
  """

  @vault_batch """
  WITH d AS (
    DELETE FROM vault_daily_metrics WHERE ctid = ANY(ARRAY(
      SELECT ctid FROM vault_daily_metrics WHERE date < $1 ORDER BY date LIMIT #{@metrics_batch}))
    RETURNING *
  )
  """

  # Deleted but never folded: a user who objected has no totals.
  @consented "WHERE NOT EXISTS (SELECT 1 FROM users u WHERE u.id = d.user_id AND u.analytics_opt_out_at IS NOT NULL)"

  # Each state column's value on the group's latest (captured) day, and the
  # upsert that keeps the newer one.
  @user_latest Enum.map_join(
                 @user_state,
                 ",\n",
                 &"(array_agg(#{&1} ORDER BY date DESC) FILTER (WHERE captured_at IS NOT NULL))[1] AS #{&1}"
               )
  @user_sets Enum.map_join(@user_state, ",\n", fn c ->
               "#{c} = CASE WHEN EXCLUDED.state_date IS NOT NULL AND " <>
                 "(r.state_date IS NULL OR EXCLUDED.state_date >= r.state_date) " <>
                 "THEN EXCLUDED.#{c} ELSE r.#{c} END"
             end)
  @vault_latest Enum.map_join(
                  @vault_state,
                  ",\n",
                  &"(array_agg(#{&1} ORDER BY date DESC))[1] AS #{&1}"
                )
  @vault_sets Enum.map_join(@vault_state, ",\n", fn c ->
                "#{c} = CASE WHEN EXCLUDED.last_date >= r.last_date THEN EXCLUDED.#{c} ELSE r.#{c} END"
              end)

  # A batch can hold several days of one account in one month, so it is
  # grouped first (ON CONFLICT cannot touch a row twice in one statement).
  # Additive columns accumulate. The state columns take the latest CAPTURED
  # day (`state_date`): a healed day (`captured_at` NULL, `Insights.Snapshot`)
  # carries no state, and replaying an older day cannot move them back.
  # Every statement is built at compile time from the column lists.
  @user_fold @user_batch <>
               """
               , g AS (
                 SELECT user_id, date_trunc('month', date)::date AS month, count(*) AS days,
                        sum(searches) AS searches, count(*) FILTER (WHERE web_edited) AS web_edit_days,
                        max(date) AS last_date,
                        max(date) FILTER (WHERE captured_at IS NOT NULL) AS state_date,
                        #{@user_latest}
                 FROM d #{@consented} GROUP BY 1, 2
               ), t AS (
                 SELECT user_id, month, jsonb_object_agg(k, v) AS mcp_tool_calls FROM (
                   SELECT d.user_id, date_trunc('month', d.date)::date AS month, e.k, sum(e.v::bigint) AS v
                   FROM d CROSS JOIN LATERAL jsonb_each_text(d.mcp_tool_calls) AS e(k, v)
                   GROUP BY 1, 2, 3
                 ) s GROUP BY 1, 2
               ), ins AS (
                 INSERT INTO user_monthly_metrics AS r
                   (user_id, month, days, searches, mcp_tool_calls, web_edit_days, last_date,
                    state_date, #{Enum.join(@user_state, ", ")})
                 SELECT g.user_id, g.month, g.days, g.searches, COALESCE(t.mcp_tool_calls, '{}'::jsonb),
                        g.web_edit_days, g.last_date, g.state_date,
                        #{Enum.map_join(@user_state, ", ", &"g.#{&1}")}
                 FROM g LEFT JOIN t ON t.user_id = g.user_id AND t.month = g.month
                 ON CONFLICT (user_id, month) DO UPDATE SET
                   days = r.days + EXCLUDED.days,
                   searches = r.searches + EXCLUDED.searches,
                   web_edit_days = r.web_edit_days + EXCLUDED.web_edit_days,
                   mcp_tool_calls = COALESCE((
                     SELECT jsonb_object_agg(k, v) FROM (
                       SELECT k, sum(v::bigint) AS v FROM (
                         SELECT * FROM jsonb_each_text(r.mcp_tool_calls)
                         UNION ALL SELECT * FROM jsonb_each_text(EXCLUDED.mcp_tool_calls)
                       ) u(k, v) GROUP BY k
                     ) s), '{}'::jsonb),
                   #{@user_sets},
                   state_date = GREATEST(r.state_date, EXCLUDED.state_date),
                   last_date = GREATEST(r.last_date, EXCLUDED.last_date),
                   updated_at = now()
               )
               SELECT count(*) FROM d
               """

  # Vault rows are always captured: the state is the latest day's.
  @vault_fold @vault_batch <>
                """
                , g AS (
                  SELECT vault_id, date_trunc('month', date)::date AS month,
                         (array_agg(user_id ORDER BY date DESC))[1] AS user_id,
                         count(*) AS days, max(date) AS last_date,
                         #{@vault_latest}
                  FROM d #{@consented} GROUP BY 1, 2
                ), ins AS (
                  INSERT INTO vault_monthly_metrics AS r
                    (vault_id, month, user_id, days, last_date, #{Enum.join(@vault_state, ", ")})
                  SELECT vault_id, month, user_id, days, last_date, #{Enum.join(@vault_state, ", ")}
                  FROM g
                  ON CONFLICT (vault_id, month) DO UPDATE SET
                    days = r.days + EXCLUDED.days,
                    #{@vault_sets},
                    last_date = GREATEST(r.last_date, EXCLUDED.last_date),
                    updated_at = now()
                )
                SELECT count(*) FROM d
                """

  @user_delete @user_batch <> "SELECT count(*) FROM d"
  @vault_delete @vault_batch <> "SELECT count(*) FROM d"

  # One clause per statement, each a compile-time constant.
  defp fold_batch(UserDailyMetric, true, cutoff, _batch),
    do: count(Repo.query!(@user_fold, [cutoff]))

  defp fold_batch(VaultDailyMetric, true, cutoff, _batch),
    do: count(Repo.query!(@vault_fold, [cutoff]))

  defp fold_batch(UserDailyMetric, false, cutoff, _batch),
    do: count(Repo.query!(@user_delete, [cutoff]))

  defp fold_batch(VaultDailyMetric, false, cutoff, _batch),
    do: count(Repo.query!(@vault_delete, [cutoff]))

  defp count(%{rows: [[n]]}), do: n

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
