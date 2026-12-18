Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddAttachmentUploadsUploadLinkExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. Upload links (spec
  `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md` sections 4.1
  and 4.5): `attachment_uploads` gains

    * `upload_link_id`: the link whose session opened this upload, or null.
      With a link credential, part-urls and complete see only sessions of
      that link; any other credential sees only sessions with none. `ON
      DELETE SET NULL`: a purged link's leftover sessions expire on the
      existing idle pass.
    * `no_replace`: set with `upload_link_id`, kept when the link is purged;
      the commit refuses `exists` over a live file
      (`Engram.Attachments.commit_row/8`).

  Expand only. Both columns are nullable or carry a constant default
  (catalog-only, no rewrite). The foreign key is added NOT VALID and then
  validated: every existing row holds null, so the scan checks nothing. The
  index on `upload_link_id` (the SET NULL lookup on a link delete) is built
  CONCURRENTLY. Brief ACCESS EXCLUSIVE locks go through `LockTimeoutRetry`;
  every statement is rerun-safe. The previous release reads neither column
  and its inserts take the defaults.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS upload_link_id uuid",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS no_replace boolean NOT NULL DEFAULT false",
      "ALTER TABLE attachment_uploads DROP CONSTRAINT IF EXISTS attachment_uploads_upload_link_id_fkey",
      """
      ALTER TABLE attachment_uploads ADD CONSTRAINT attachment_uploads_upload_link_id_fkey
        FOREIGN KEY (upload_link_id) REFERENCES upload_links(id) ON DELETE SET NULL NOT VALID
      """,
      "ALTER TABLE attachment_uploads VALIDATE CONSTRAINT attachment_uploads_upload_link_id_fkey"
    ])

    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS attachment_uploads_upload_link_id
      ON attachment_uploads (upload_link_id) WHERE upload_link_id IS NOT NULL
    """
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS attachment_uploads_upload_link_id"

    alter table(:attachment_uploads) do
      remove_if_exists :no_replace, :boolean
      remove_if_exists :upload_link_id, :binary_id
    end
  end
end
