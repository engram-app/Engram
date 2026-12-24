defmodule Engram.Insights.VaultMonthlyMetric do
  @moduledoc """
  One vault's size at the end of the last folded day of a month, from
  `vault_daily_metrics` (`Engram.Workers.AnalyticsEventsPrune`). Vault id
  only, never its name. Deleted when the user opts out of analytics.
  """
  use Ecto.Schema

  @primary_key false

  schema "vault_monthly_metrics" do
    field :vault_id, Ecto.UUID, primary_key: true
    field :month, :date, primary_key: true
    field :user_id, Ecto.UUID
    field :days, :integer, default: 0
    field :last_date, :date
    field :notes, :integer, default: 0
    field :note_bytes, :integer, default: 0
    field :attachments, :integer, default: 0
    field :attachment_bytes, :integer, default: 0
    field :folders, :integer, default: 0
    field :links, :integer, default: 0
    field :tags, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end
end
