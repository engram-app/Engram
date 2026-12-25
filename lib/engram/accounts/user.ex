defmodule Engram.Accounts.User do
  @moduledoc false
  use Engram.Schema

  # T3.0.5 — Allowlist serialization. Anything not listed is invisible to
  # Jason.encode!/1 even if a future controller does `json(conn, %{user: user})`.
  @derive {Jason.Encoder, only: [:id, :email, :role, :display_name, :created_at, :updated_at]}

  @type t :: %__MODULE__{}

  # Every value `users.role` can hold. `operator` is granted only by
  # `Engram.Release.grant_operator/1`; `Accounts.set_role/2` sets the rest.
  @roles ~w(admin member operator)

  @doc "Every value `users.role` can hold."
  def roles, do: @roles

  @doc """
  The roles of the people who run this install: `admin` on self-host,
  `operator` on SaaS.
  """
  @spec staff_roles() :: [String.t()]
  def staff_roles, do: ~w(admin operator)

  schema "users" do
    field :email, :string, redact: true
    field :normalized_email, :string, redact: true
    field :external_id, :string
    field :password_hash, :string, redact: true
    field :role, :string, default: "member"
    field :display_name, :string, redact: true
    # UI language as a BCP 47 tag ("pt-BR"), reported by the web app / plugin.
    field :locale, :string
    field :encrypted_dek, :binary, redact: true
    field :dek_version, :integer, default: 1, redact: true
    field :key_provider, :string, default: "local", redact: true
    field :dek_rotation_locked_at, :utc_datetime_usec
    # The key a rotation is moving to, sealed (`Engram.Crypto.RotationLock`).
    field :encrypted_dek_pending, :binary, redact: true
    # Moves when a rotation starts and when it finishes, never otherwise.
    field :dek_generation, :integer, default: 1
    # When a DEK rotation was first deferred on pending attachment verifies
    # (`Engram.Crypto.RotationLock.acquire/2`): the drain clock.
    field :dek_rotation_requested_at, :utc_datetime_usec
    field :phone_verified_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
    field :suspended_at, :utc_datetime_usec
    field :inactivity_warning_60_at, :utc_datetime_usec
    field :inactivity_warning_80_at, :utc_datetime_usec
    field :onboarding_profile, :map, default: %{}
    field :free_tier_accepted_at, :utc_datetime_usec
    field :analytics_opt_out_at, :utc_datetime_usec

    belongs_to :plan, Engram.Billing.Plan
    has_one :subscription, Engram.Billing.Subscription
    has_many :notes, Engram.Notes.Note
    has_many :api_keys, Engram.Accounts.ApiKey
    has_many :vaults, Engram.Vaults.Vault

    timestamps(type: :utc_datetime, inserted_at: :created_at)
  end
end
