Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.RefundReverifyEmbedBucket do
  use Ecto.Migration

  alias Engram.Repo.Migrations.MigrationLog

  @moduledoc """
  Gives back the embed allowance the daily re-verify spent on 2026-12-26
  (#3382; the cause is fixed in #3403). That run re-indexed old notes and
  charged each owner's refilling bucket, which takes a year to refill.

  The daily snapshots say how much: `embed_tokens_used` is the lifetime meter
  at 00:40 UTC the next day, so the rows of 12-25 and 12-26 stand before and
  after the run (10:02 UTC). An account gets back all it spent between them,
  its own edits of that day included: the meter does not tell them apart.

  Only accounts with a bucket in use. A NULL bucket is already full, and a NULL
  `embed_budget_pct` is a plan without a bucket. The balance may pass the
  capacity here: every read and take clamps it (`UsageMeters.bucket_take/4`).
  The lifetime meter stays, those tokens were really spent.

  One UPDATE over `usage_meters`, by primary key. Neither table is a tenant
  table, so no FORCE RLS handling. Runs once: `sql/0` is not idempotent.
  """

  @sql """
  WITH refund AS (
    UPDATE usage_meters m
       SET embed_bucket_tokens =
             m.embed_bucket_tokens + (after.embed_tokens_used - before.embed_tokens_used)
      FROM user_daily_metrics before
      JOIN user_daily_metrics after ON after.user_id = before.user_id
     WHERE before.date = DATE '2026-12-25'
       AND after.date = DATE '2026-12-26'
       AND after.embed_budget_pct IS NOT NULL
       AND after.embed_tokens_used > before.embed_tokens_used
       AND m.user_id = before.user_id
       AND m.embed_bucket_tokens IS NOT NULL
    RETURNING after.embed_tokens_used - before.embed_tokens_used AS tokens
  )
  SELECT count(*)::bigint, COALESCE(sum(tokens), 0)::bigint FROM refund
  """

  @doc false
  def sql, do: @sql

  def up do
    started = MigrationLog.now()
    %{rows: [[accounts, tokens]]} = repo().query!(@sql, [], [])
    MigrationLog.done(__MODULE__, [accounts: accounts, tokens: tokens], started)
  end

  # A refund is not taken back.
  def down, do: :ok
end
