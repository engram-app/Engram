defmodule Engram.SecurityEvents.Event do
  @moduledoc "One change in what can reach an account. Owned by `Engram.SecurityEvents`."
  use Engram.Schema

  @type t :: %__MODULE__{}

  schema "security_events" do
    field :user_id, Ecto.UUID
    # A string, not an enum: a release must be able to load a kind that a newer
    # one wrote.
    field :kind, :string
    # `name`, and `type` for a revoked connection. The name is user text.
    field :metadata, :map, redact: true
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
  end
end
