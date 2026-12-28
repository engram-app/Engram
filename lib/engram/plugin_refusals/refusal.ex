defmodule Engram.PluginRefusals.Refusal do
  @moduledoc "One user refused by one plugin floor. Owned by `Engram.PluginRefusals`."
  use Engram.Schema

  @type t :: %__MODULE__{}

  schema "plugin_refusals" do
    field :user_id, Ecto.UUID
    field :floor, :string
    # The last version refused; nil for a plugin older than the version header.
    field :plugin_version, :string
    field :first_refused_at, :utc_datetime
    field :last_refused_at, :utc_datetime
    # First refusal at least three days after `first_refused_at`, flag on or
    # off. Not set while the 90-day limit holds the row back.
    field :due_at, :utc_datetime
    field :email_queued_at, :utc_datetime
  end
end
