defmodule Engram.Attachments.ResealRecord do
  @moduledoc """
  One attachment moved (or being moved) from format 1 to format 2
  (`attachment_reseals`). Owned by `Engram.Attachments.Reseal`, which has the
  life cycle.
  """
  use Engram.Schema

  @type t :: %__MODULE__{}

  schema "attachment_reseals" do
    field :user_id, Ecto.UUID
    field :vault_id, Ecto.UUID
    field :attachment_id, Ecto.UUID
    # The format 1 object and what opens it again.
    field :old_key, :string, redact: true
    field :old_nonce, :binary, redact: true
    field :old_version_id, :string
    field :old_key_fp, :integer
    # The format 2 object made from it.
    field :new_key, :string, redact: true
    # `users.dek_version` the old object is sealed under.
    field :dek_version, :integer
    # nil: the attachment does not point at `new_key` (not yet, or put back).
    field :swapped_at, :utc_datetime
    # Claimed for deletion: no swap or put back may use the record any more.
    field :dropping_at, :utc_datetime
    field :inserted_at, :utc_datetime, read_after_writes: true
  end
end
