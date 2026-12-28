defmodule Engram.Auth.DeviceAuthorization do
  @moduledoc false
  use Engram.Schema
  import Ecto.Changeset

  schema "device_authorizations" do
    field :device_code, :string, redact: true
    field :user_code, :string, redact: true
    field :client_id, :string
    field :status, :string, default: "pending"
    field :expires_at, :utc_datetime
    field :vault_name, :string, redact: true
    # User-chosen connection name, validated by `Engram.OAuth.resolve_label/1`.
    field :label, :string
    field :device_name, :string, redact: true
    # The IP that started the flow (`POST /api/auth/device`), compared with the
    # approving browser's on /link and never shown. Lives as long as the
    # pending row (`DeviceFlow.cleanup_expired/0`, an hour past expiry).
    field :requester_ip, :string, redact: true

    belongs_to :user, Engram.Accounts.User
    belongs_to :vault, Engram.Vaults.Vault
    belongs_to :viewer_user, Engram.Accounts.User, foreign_key: :viewer_user_id

    timestamps(type: :utc_datetime, updated_at: false)
  end

  def changeset(auth, attrs) do
    auth
    |> cast(attrs, [
      :device_code,
      :user_code,
      :client_id,
      :status,
      :expires_at,
      :vault_name,
      :device_name,
      :requester_ip
    ])
    |> validate_required([:device_code, :user_code, :client_id, :status, :expires_at])
    # varchar(255) columns; Postgres counts codepoints. client_id arrives
    # unchecked from the public POST /api/auth/device body.
    |> validate_length(:client_id, max: 255, count: :codepoints)
    |> validate_length(:vault_name, max: 100, count: :codepoints)
    |> validate_inclusion(:status, ~w(pending authorized consumed expired))
    |> unique_constraint(:device_code)
    |> unique_constraint(:user_code)
  end

  def authorize_changeset(auth, attrs) do
    auth
    |> cast(attrs, [:user_id, :vault_id, :status, :label, :expires_at])
    |> validate_required([:user_id, :vault_id, :status, :expires_at])
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:vault_id)
  end
end
