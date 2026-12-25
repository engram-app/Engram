defmodule Engram.Crypto.RotationProgress do
  @moduledoc """
  One user's key rotation that has started and is not finished (#3198). The
  saved new key itself is on the user row (`users.encrypted_dek_pending`).

  `slice` numbers the runs: a run that finds another number here has been
  taken over. `heartbeat_at` is NULL once a run has stopped cleanly.
  `file_nonces` is `RotationLock.save_file_nonce!/4`'s.
  """
  use Ecto.Schema

  @primary_key {:user_id, Ecto.UUID, autogenerate: false}
  schema "dek_rotation_progress" do
    field :state, :string, default: "sweeping"
    field :slice, :integer, default: 1
    field :cursor, :map, default: %{}
    field :unreadable, :map, default: %{}
    field :file_nonces, :map, default: %{}
    field :encrypted_old_dek, :binary, redact: true
    field :heartbeat_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
  end
end
