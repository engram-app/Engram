defmodule Engram.Accounts.Export.Schema do
  @moduledoc """
  Ecto schema for the `account_exports` table.

  Statuses: pending → running → ready → expired. (or failed at any point.)
  Reasons: user_request | pre_delete | inactivity.
  """

  use Engram.Schema
  import Ecto.Changeset

  @statuses ~w[pending running ready failed expired]a
  @reasons ~w[user_request pre_delete inactivity]a

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          user_id: Ecto.UUID.t() | nil,
          status: atom() | nil,
          s3_keys: [map()],
          s3_upload_ids: [map()],
          size_bytes: integer() | nil,
          error_reason: String.t() | nil,
          ready_at: DateTime.t() | nil,
          expires_at: DateTime.t() | nil,
          downloaded_at: DateTime.t() | nil,
          reason: atom() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "account_exports" do
    field :status, Ecto.Enum, values: @statuses
    field :s3_keys, {:array, :map}, default: []
    field :s3_upload_ids, {:array, :map}, default: []
    field :size_bytes, :integer
    field :error_reason, :string
    field :ready_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :downloaded_at, :utc_datetime_usec
    field :reason, Ecto.Enum, values: @reasons

    belongs_to :user, Engram.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @error_reason_max 255

  def changeset(struct, attrs) do
    struct
    |> cast(attrs, [
      :user_id,
      :status,
      :s3_keys,
      :s3_upload_ids,
      :size_bytes,
      :error_reason,
      :ready_at,
      :expires_at,
      :downloaded_at,
      :reason
    ])
    # varchar(255), written from an inspected error term of any size. An
    # overflow raised on the very UPDATE meant to record the failure, leaving
    # the export stuck in :running. Truncate rather than reject: the reason is
    # diagnostic, the :failed status is what must land.
    |> update_change(:error_reason, &Engram.Text.truncate(&1, @error_reason_max))
    |> validate_required([:user_id, :status, :reason])
    |> unique_constraint(:user_id, name: :account_exports_one_active_per_user)
  end

  def statuses, do: @statuses
  def reasons, do: @reasons
end
