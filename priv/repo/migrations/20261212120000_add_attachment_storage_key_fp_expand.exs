Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddAttachmentStorageKeyFpExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. Direct-to-S3 attachments part 2 (Engram #2896, the #2902
  review's rollback carry-ins (a) and (b)).

  `attachments.storage_key_fp`: the first 8 bytes of SHA-256 of the
  `storage_key` the row's write stored, set by every write of this release
  next to `storage_version_id` and the verify columns. A release older than
  0.111.0 rewrites a row's `storage_key` without knowing those columns, so
  after a roll-forward the row still names the old object's version and
  verdict. A fingerprint that no longer matches the key says so: the version
  is treated as unknown (one lazy HEAD) and the verdict as the older
  release's own server-sealed write (verified). NULL: written before this
  column, read as "version unknown".

  8 bytes a row, not the key text. Expand only: nullable, catalog-only on
  Postgres 11+ (no rewrite); the brief ACCESS EXCLUSIVE lock goes through
  `LockTimeoutRetry`. Rerun-safe. The previous release never reads it.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS storage_key_fp bigint"
    ])
  end

  def down do
    alter table(:attachments) do
      remove_if_exists :storage_key_fp, :bigint
    end
  end
end
