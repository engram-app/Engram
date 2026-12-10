Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddAttachmentVerifyColumnsExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. Direct-to-S3 client-sealed attachments (Engram #2896, spec
  `docs/superpowers/specs/2026-12-09-direct-s3-attachments.md` section 4).

  `attachments`:
    * `verified` (three-state): `true` served, `NULL` a direct write whose
      `VerifyAttachment` read-back is pending, `false` a failed read-back.
      Default `true`, so every existing row reads as verified with no row
      rewrite; every write sets it explicitly (`Attachments.write_row/5`).
    * `verify_failure`: why a row is `false` (operators and re-verify only).
    * `verify_requested_at`: when a row went pending (the alert and the
      re-enqueue order by it; a move bumps `updated_at`).
    * `verify_reenqueues`: re-enqueues the sweep has counted for this row
      version (give-up at 3).
    * `content_hash_version`: 1 = HMAC over the plaintext, 2 = HMAC over the
      v2 plaintext digest. Existing rows are 1; no backfill.
    * `content_hash_key_version`: the DEK version `content_hash` was made
      under (NULL = unknown, every existing row).
    * `storage_version_id`: the S3 object version the row's bytes are, so a
      download URL can pin it.

  `attachment_uploads`: `direct` (a client-sealed session) and
  `storage_version_id` (recorded when S3 assembles the object).

  `users.dek_rotation_requested_at`: when a deferred DEK rotation first
  waited on pending verifies (the 10-minute drain clock).

  Expand only. Every ADD COLUMN is nullable or has a constant default, which
  is catalog-only on Postgres 11+ (no rewrite). The brief ACCESS EXCLUSIVE
  locks go through `LockTimeoutRetry`. Rerun-safe (`IF NOT EXISTS`). The
  previous release reads none of these columns.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS verified boolean DEFAULT true",
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS verify_failure text",
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS verify_requested_at timestamptz",
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS verify_reenqueues integer NOT NULL DEFAULT 0",
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS content_hash_version smallint NOT NULL DEFAULT 1",
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS content_hash_key_version integer",
      "ALTER TABLE attachments ADD COLUMN IF NOT EXISTS storage_version_id text",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS direct boolean NOT NULL DEFAULT false",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS storage_version_id text",
      "ALTER TABLE users ADD COLUMN IF NOT EXISTS dek_rotation_requested_at timestamptz"
    ])
  end

  def down do
    alter table(:users) do
      remove_if_exists :dek_rotation_requested_at, :utc_datetime_usec
    end

    alter table(:attachment_uploads) do
      remove_if_exists :storage_version_id, :text
      remove_if_exists :direct, :boolean
    end

    alter table(:attachments) do
      remove_if_exists :storage_version_id, :text
      remove_if_exists :content_hash_key_version, :integer
      remove_if_exists :content_hash_version, :smallint
      remove_if_exists :verify_reenqueues, :integer
      remove_if_exists :verify_requested_at, :utc_datetime_usec
      remove_if_exists :verify_failure, :text
      remove_if_exists :verified, :boolean
    end
  end
end
