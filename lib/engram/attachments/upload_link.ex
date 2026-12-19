defmodule Engram.Attachments.UploadLink do
  @moduledoc """
  One upload link (`upload_links`, spec 2026-12-18 section 4.1): a scoped,
  single-use upload capability. Owned by `Engram.Attachments.UploadLinks`;
  only hashes of its tokens and the encrypted folder are stored.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ecto.UUID, autogenerate: false}
  schema "upload_links" do
    field :user_id, Ecto.UUID
    field :vault_id, Ecto.UUID
    field :kind, :string
    field :token_hash, :string, redact: true
    field :session_hash, :string, redact: true
    field :folder_ciphertext, :binary, redact: true
    field :folder_nonce, :binary
    field :max_bytes, :integer
    field :max_files, :integer
    field :used_bytes, :integer, default: 0
    field :used_files, :integer, default: 0
    field :expires_at, :utc_datetime
    field :redeemed_at, :utc_datetime
    field :session_expires_at, :utc_datetime
    field :last_used_at, :utc_datetime
    field :grant_id, Ecto.UUID
    field :api_key_id, Ecto.UUID
    field :purge_after, :utc_datetime
    field :inserted_at, :utc_datetime, read_after_writes: true
  end
end
