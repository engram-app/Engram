defmodule Engram.Repo.Migrations.CreateAttachmentDownloadCopiesExpand do
  use Ecto.Migration

  # Every index is built on the table this migration creates, still empty
  # and unreferenced, so a plain CREATE INDEX blocks nothing; squawk cannot
  # see that the table is new.
  # squawk-ignore: require-concurrent-index-creation

  @moduledoc """
  phase/expand. `attachment_download_copies` (spec
  `docs/superpowers/specs/2026-12-24-mcp-direct-downloads.md`): one
  short-lived decrypted copy of an attachment in the private staging bucket,
  which an MCP agent downloads through a presigned GET. A row pins the
  stored object the copy was made from (`source_key`, fresh per write, so an
  overwritten file never matches), and `object_key` is the pointer meaning
  "plaintext may still be in storage": cleared only after the storage delete
  succeeded.

  Tenant-scoped exactly like `upload_links` (FORCE RLS, tenant policy,
  maintenance bypass). `attachment_id` has no foreign key on purpose: a
  cascade would drop the pointer before the plaintext.

  Nothing reads it in the previous release; the feature is behind the
  default-off `mcp_direct_downloads` flag. Additive only.
  """

  def up do
    execute "SET lock_timeout = '5s'"

    execute """
    CREATE TABLE IF NOT EXISTS attachment_download_copies (
      id uuid PRIMARY KEY DEFAULT uuidv7(),
      user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      vault_id uuid NOT NULL REFERENCES vaults(id) ON DELETE CASCADE,
      attachment_id uuid NOT NULL,
      source_key text NOT NULL,
      size_bytes bigint NOT NULL CHECK (size_bytes > 0),
      object_key text,
      s3_upload_id text,
      ready_at timestamptz,
      failed_at timestamptz,
      dropped_at timestamptz,
      expires_at timestamptz NOT NULL,
      inserted_at timestamptz NOT NULL DEFAULT now()
    )
    """

    # One live copy per stored object, and the delete hooks' lookup.
    execute """
    CREATE UNIQUE INDEX IF NOT EXISTS attachment_download_copies_live
      ON attachment_download_copies (attachment_id, source_key) WHERE dropped_at IS NULL
    """

    # The hourly budget, the open-copy cap and the users foreign key.
    execute """
    CREATE INDEX IF NOT EXISTS attachment_download_copies_user_id
      ON attachment_download_copies (user_id, inserted_at)
    """

    execute """
    CREATE INDEX IF NOT EXISTS attachment_download_copies_vault_id
      ON attachment_download_copies (vault_id)
    """

    # The sweep's backlog and the oldest-copy gauge: rows with bytes only.
    execute """
    CREATE INDEX IF NOT EXISTS attachment_download_copies_bytes
      ON attachment_download_copies (inserted_at, id) WHERE object_key IS NOT NULL
    """

    # The purge of spent rows.
    execute """
    CREATE INDEX IF NOT EXISTS attachment_download_copies_spent
      ON attachment_download_copies (inserted_at) WHERE object_key IS NULL
    """

    execute "ALTER TABLE attachment_download_copies ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE attachment_download_copies FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY tenant_isolation_attachment_download_copies ON attachment_download_copies
      USING (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
      WITH CHECK (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
    """

    execute """
    CREATE POLICY maintenance_all ON attachment_download_copies TO engram_maintenance
      USING (true) WITH CHECK (true)
    """

    execute "GRANT SELECT, INSERT, UPDATE, DELETE ON attachment_download_copies TO engram_app"

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TABLE IF EXISTS attachment_download_copies"
  end
end
