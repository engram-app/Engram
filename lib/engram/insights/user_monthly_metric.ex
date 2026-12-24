defmodule Engram.Insights.UserMonthlyMetric do
  @moduledoc """
  One account's totals for one month, folded from `user_daily_metrics` as
  each day passes its 90-day retention (`Engram.Workers.AnalyticsEventsPrune`).
  Deleted when the user opts out of analytics, like the daily rows.
  """
  use Ecto.Schema

  @primary_key false
  @foreign_key_type Ecto.UUID

  schema "user_monthly_metrics" do
    field :user_id, Ecto.UUID, primary_key: true
    field :month, :date, primary_key: true
    field :days, :integer, default: 0
    field :searches, :integer, default: 0
    field :mcp_tool_calls, :map, default: %{}
    field :web_edit_days, :integer, default: 0
    field :last_date, :date
    field :state_date, :date
    field :plan, :string
    field :subscription_status, :string
    field :vault_count, :integer
    field :notes, :integer
    field :note_bytes, :integer
    field :attachments, :integer
    field :attachment_bytes, :integer
    timestamps(type: :utc_datetime_usec)
  end
end
