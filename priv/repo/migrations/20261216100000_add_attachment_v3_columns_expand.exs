Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddAttachmentV3ColumnsExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. Attachment format v3 (spec 2026-12-16 sections 5 and 8).

  `attachments.segment_index`: the sealed segment index of a format-3 row
  (`nonce || ct || tag`, at most about 40 KB), sealed under the row's own
  file key, so a DEK rotation never touches it. `attachments.sealed_size`:
  the stored object's byte size, for cost metrics only, never served.
  Both NULL on every format-1 and format-2 row (`Attachment.changeset/2`).

  Expand only: two nullable columns, catalog-only on Postgres 11+ (no
  rewrite); the brief ACCESS EXCLUSIVE lock goes through `LockTimeoutRetry`.
  Rerun-safe. The previous release never reads them, and writes no format-3
  row (it has no `Engram.Attachments.Format`).
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS segment_index bytea",
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS sealed_size bigint"
    ])
  end

  def down do
    alter table(:attachments) do
      remove_if_exists :sealed_size, :bigint
      remove_if_exists :segment_index, :binary
    end
  end
end
