defmodule Engram.Repo.Migrations.CreateMonthlyMetricsRollupsExpand do
  use Ecto.Migration

  # squawk-ignore-file
  #
  # Two tables created empty, so require-concurrent-index-creation and
  # prefer-bigint-over-int are moot (same reasoning as the insights tables).
  #
  # phase/expand: monthly rollups of user_daily_metrics and
  # vault_daily_metrics (scale audit F6, D4). The daily rows keep 90 days;
  # `Engram.Workers.AnalyticsEventsPrune` folds each day into its month here
  # in the same transaction that deletes it, so the totals outlive the raw
  # rows. Additive sums (`days`, `searches`, `mcp_tool_calls`,
  # `web_edit_days`) accumulate; the state columns hold the month's latest
  # captured day (`state_date` for users, `last_date` for vaults). No note content, titles, paths or names.
  # Not tenant tables (no RLS), like the daily tables; rows cascade with the
  # account or vault.
  def change do
    create table(:user_monthly_metrics, primary_key: false) do
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), primary_key: true
      add :month, :date, primary_key: true
      add :days, :integer, null: false, default: 0
      add :searches, :bigint, null: false, default: 0
      add :mcp_tool_calls, :jsonb, null: false, default: "{}"
      add :web_edit_days, :integer, null: false, default: 0
      add :last_date, :date, null: false
      # The latest folded day with captured state (`captured_at` set); the
      # state columns are that day's. NULL while only healed days folded.
      add :state_date, :date
      add :plan, :text
      add :subscription_status, :text
      add :vault_count, :bigint
      add :notes, :bigint
      add :note_bytes, :bigint
      add :attachments, :bigint
      add :attachment_bytes, :bigint
      add :inserted_at, :timestamptz, null: false, default: fragment("now()")
      add :updated_at, :timestamptz, null: false, default: fragment("now()")
    end

    create table(:vault_monthly_metrics, primary_key: false) do
      add :vault_id, references(:vaults, type: :uuid, on_delete: :delete_all), primary_key: true
      add :month, :date, primary_key: true
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :days, :integer, null: false, default: 0
      add :last_date, :date, null: false
      add :notes, :bigint, null: false, default: 0
      add :note_bytes, :bigint, null: false, default: 0
      add :attachments, :bigint, null: false, default: 0
      add :attachment_bytes, :bigint, null: false, default: 0
      add :folders, :bigint, null: false, default: 0
      add :links, :bigint, null: false, default: 0
      add :tags, :bigint, null: false, default: 0
      add :inserted_at, :timestamptz, null: false, default: fragment("now()")
      add :updated_at, :timestamptz, null: false, default: fragment("now()")
    end

    create index(:vault_monthly_metrics, [:user_id])

    for table <- ~w(user_monthly_metrics vault_monthly_metrics) do
      execute(
        "GRANT SELECT, INSERT, UPDATE, DELETE ON #{table} TO engram_app",
        "REVOKE ALL ON #{table} FROM engram_app"
      )
    end
  end
end
