defmodule Engram.Attachments.DownloadCopy do
  @moduledoc """
  One short-lived decrypted copy of an attachment in the private staging
  bucket (`attachment_download_copies`). Owned by
  `Engram.Attachments.DownloadCopies`, which has the life cycle.
  """
  use Engram.Schema

  @type t :: %__MODULE__{}

  schema "attachment_download_copies" do
    field :user_id, Ecto.UUID
    field :vault_id, Ecto.UUID
    field :attachment_id, Ecto.UUID
    # The attachment row's `storage_key` the copy is made from. Every write
    # stores under a fresh key, so this pins the version.
    field :source_key, :string, redact: true
    field :size_bytes, :integer
    # Set while plaintext may exist in the staging bucket; cleared only after
    # the storage delete succeeded. A secret: never logged, never a job arg.
    field :object_key, :string, redact: true
    field :s3_upload_id, :string, redact: true
    field :ready_at, :utc_datetime
    field :failed_at, :utc_datetime
    # No longer handed out; its bytes go next.
    field :dropped_at, :utc_datetime
    # The last URL's expiry (ready), or the deadline to become ready.
    field :expires_at, :utc_datetime
    field :inserted_at, :utc_datetime, read_after_writes: true
  end
end
