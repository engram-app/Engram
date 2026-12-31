defmodule Engram.Maintenance.PrunePlansTest do
  @moduledoc """
  Every retention prune on `Engram.Maintenance.Prune.batched/3` keeps the plan
  it was written for. The cron reuses a prepared GENERIC plan, and a LIMIT
  bound as a parameter (`limit: ^batch`) can flip that plan to another index:
  AnalyticsEventsPrune lost its BRIN that way (review of #2424). So a prune
  whose plan depends on the LIMIT inlines it as a literal.
  """
  use Engram.DataCase, async: false

  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Workers.AnalyticsEventsPrune

  defp deletes(fun, table) do
    {_, queries} = QueryRecorder.record(fun)
    me = self()
    for %{sql: "DELETE" <> _ = sql, pid: ^me} <- queries, sql =~ ~s("#{table}"), do: sql
  end

  test "install_pings: the batch LIMIT is a literal" do
    [sql | _] =
      deletes(
        fn -> Engram.Workers.InstallPingsPruner.perform(%Oban.Job{}) end,
        "install_pings"
      )

    refute sql =~ ~r/LIMIT \$\d/i, sql
  end

  # The BRIN plan itself, on realistic rows: AnalyticsEventsBrinPlanTest.
  test "analytics_events: the batch LIMIT is a literal" do
    [sql | _] =
      deletes(
        fn -> AnalyticsEventsPrune.perform(%Oban.Job{}) end,
        "analytics_events"
      )

    refute sql =~ ~r/LIMIT \$\d/i, sql
  end

  test "security_events: the batch LIMIT is a literal" do
    [sql | _] =
      deletes(
        fn -> AnalyticsEventsPrune.perform(%Oban.Job{}) end,
        "security_events"
      )

    refute sql =~ ~r/LIMIT \$\d/i, sql
  end

  # Prod's mix (scale audit F1: 27% mcp_tool_called, 15% token issued) on
  # both sides of the 90-day cutoff, seq scans allowed. A bitmap scan reads
  # every entry past the cutoff before the LIMIT applies, so each batch would
  # cost the whole backlog; an ordered index scan stops at the batch.
  test "analytics_events raw 90-day batches: an ordered index scan, then pk probes" do
    now = DateTime.utc_now()

    # Enough rows that a batch (5,000) is a small part of each event's
    # backlog, as in prod (1.2M rows): on fewer the LIMIT never stops a scan
    # early and a bitmap is the cheaper plan.
    for chunk <- Enum.chunk_every(1..120_000, 15_000) do
      Repo.insert_all(
        Engram.Analytics.Event,
        for n <- chunk do
          event =
            cond do
              rem(n, 100) < 27 -> "mcp_tool_called"
              rem(n, 100) < 42 -> "mcp_oauth_token_issued"
              true -> "e#{rem(n, 20)}"
            end

          %{event: event, props: %{}, inserted_at: DateTime.add(now, -rem(n, 200), :day)}
        end
      )
    end

    # Recorded in a savepoint rolled back after, so the plan sees the backlog.
    {:error, [_two_year | raw]} =
      Repo.transaction(fn ->
        Repo.rollback(
          deletes(
            fn -> AnalyticsEventsPrune.perform(%Oban.Job{}) end,
            "analytics_events"
          )
        )
      end)

    assert length(raw) >= 2

    # The seed's mcp_tool_called backlog is about two batches; the token
    # backlog barely one, where a bitmap is as cheap (it reads one batch).
    [sql | _] = for sql <- raw, sql =~ "'mcp_tool_called'", do: sql
    refute sql =~ ~r/LIMIT \$\d/i, sql
    plan = QueryPlan.generic_plan(sql, analyze: ["analytics_events"], fresh: true, seqscan: true)
    assert plan =~ "Index Scan using analytics_events_event_inserted_at_index", plan
    refute plan =~ "Bitmap", plan
    refute plan =~ "Seq Scan", plan
    assert Enum.any?(raw, &(&1 =~ "'mcp_oauth_token_issued'"))
  end

  # Daily metrics fold-and-delete (D4): a literal LIMIT on an ordered walk of
  # the `date` index, then tuple-id deletes, so a batch never reads the
  # backlog (a whole day is a million rows at 1M users).
  test "daily metrics: each fold batch walks the date index under a literal LIMIT" do
    {_, queries} =
      QueryRecorder.record(fn -> AnalyticsEventsPrune.perform(%Oban.Job{}) end)

    me = self()

    for table <- ~w(user_daily_metrics vault_daily_metrics) do
      [sql | _] =
        for %{sql: "WITH d AS" <> _ = sql, pid: ^me} <- queries,
            sql =~ "DELETE FROM #{table}",
            do: sql

      assert sql =~ ~r/LIMIT 5000\b/, sql
      refute sql =~ ~r/LIMIT \$\d/i, sql
      plan = QueryPlan.generic_plan(sql, analyze: [table])
      assert plan =~ "#{table}_date_index", plan
      assert plan =~ "Tid Scan", plan
    end
  end

  test "idempotency_keys: the expiry index serves the batch" do
    [sql | _] = deletes(fn -> Engram.Idempotency.prune_expired() end, "idempotency_keys")

    assert QueryPlan.generic_plan(sql, analyze: ["idempotency_keys"], fresh: true) =~
             "idempotency_keys_expires_at_index"
  end
end
