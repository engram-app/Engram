Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddAttachmentUploadsStagedExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. MCP staged direct uploads (spec
  `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md` section 13): an
  agent PUTs plaintext parts into the private staging bucket and
  `Engram.Workers.SealAttachment` seals them to format v3.

  `attachment_uploads`:
    * `server_seal`: a staged session (the server seals). Default false, so
      every existing session keeps its meaning.
    * `staging_key`: set while plaintext may still exist in the staging
      bucket, cleared only after the storage delete succeeded.
    * `sealed_key`, `sealed_upload_id`, `sealed_version_id`: the sealed
      object the seal job writes into the attachments bucket.
    * `part_sums_ct`: the per-part SHA-256 values S3 reported, sealed under
      the file key (never raw).
    * `seal_base_id`, `seal_base_storage_key`: the live row at the path when
      complete ran (the compare-and-set base of the seal commit).
    * `sealing_at`, `superseded_at`, `seal_error`: complete time and the
      terminal states.

  Partial indexes ship in the next migration (CONCURRENTLY).

  Expand only: every ADD COLUMN is nullable or has a constant default
  (catalog-only, no rewrite); the brief ACCESS EXCLUSIVE locks go through
  `LockTimeoutRetry`. Rerun-safe. The previous release reads none of these
  columns and writes only rows that take the defaults.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS server_seal boolean NOT NULL DEFAULT false",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS staging_key text",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS sealed_key text",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS sealed_upload_id text",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS sealed_version_id text",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS part_sums_ct bytea",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS seal_base_id uuid",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS seal_base_storage_key text",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS sealing_at timestamptz",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS superseded_at timestamptz",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS seal_error text"
    ])
  end

  def down do
    alter table(:attachment_uploads) do
      remove_if_exists :seal_error, :text
      remove_if_exists :superseded_at, :timestamptz
      remove_if_exists :sealing_at, :timestamptz
      remove_if_exists :seal_base_storage_key, :text
      remove_if_exists :seal_base_id, :uuid
      remove_if_exists :part_sums_ct, :binary
      remove_if_exists :sealed_version_id, :text
      remove_if_exists :sealed_upload_id, :text
      remove_if_exists :sealed_key, :text
      remove_if_exists :staging_key, :text
      remove_if_exists :server_seal, :boolean
    end
  end
end
