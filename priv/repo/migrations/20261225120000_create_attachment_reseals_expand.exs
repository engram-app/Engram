defmodule Engram.Repo.Migrations.CreateAttachmentResealsExpand do
  use Ecto.Migration

  # Every index is built on the table this migration creates, still empty
  # and unreferenced, so a plain CREATE INDEX blocks nothing; squawk cannot
  # see that the table is new.
  # squawk-ignore: require-concurrent-index-creation

  @moduledoc """
  phase/expand. `attachment_reseals`: one row per attachment whose content
  `Engram.Attachments.Reseal` moved (or is moving) from format 1 to format 2.
  It names both stored objects and holds the old content nonce, so the row
  can be put back until the old object is deleted, and no object is left in
  storage that nothing names.

  Tenant-scoped like `attachment_download_copies` (FORCE RLS, tenant policy,
  maintenance bypass). `vault_id` and `attachment_id` have no foreign key on
  purpose: a cascade would drop the pointer before the object. An account
  delete removes the user's whole storage prefix, so `user_id` may cascade.

  Nothing reads it in the previous release. Additive only.
  """

  def up do
    execute "SET lock_timeout = '5s'"

    execute """
    CREATE TABLE IF NOT EXISTS attachment_reseals (
      id uuid PRIMARY KEY DEFAULT uuidv7(),
      user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      vault_id uuid NOT NULL,
      attachment_id uuid NOT NULL,
      old_key text NOT NULL,
      old_nonce bytea NOT NULL,
      old_version_id text,
      old_key_fp bigint,
      new_key text NOT NULL,
      dek_version bigint NOT NULL,
      swapped_at timestamptz,
      dropping_at timestamptz,
      inserted_at timestamptz NOT NULL DEFAULT now()
    )
    """

    execute """
    CREATE UNIQUE INDEX IF NOT EXISTS attachment_reseals_attachment_id
      ON attachment_reseals (attachment_id)
    """

    execute """
    CREATE INDEX IF NOT EXISTS attachment_reseals_user_id
      ON attachment_reseals (user_id)
    """

    execute "ALTER TABLE attachment_reseals ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE attachment_reseals FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY tenant_isolation_attachment_reseals ON attachment_reseals
      USING (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
      WITH CHECK (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
    """

    execute """
    CREATE POLICY maintenance_all ON attachment_reseals TO engram_maintenance
      USING (true) WITH CHECK (true)
    """

    execute "GRANT SELECT, INSERT, UPDATE, DELETE ON attachment_reseals TO engram_app"

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TABLE IF EXISTS attachment_reseals"
  end
end
