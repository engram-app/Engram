defmodule Engram.Repo.Migrations.CreateCrdtLineageArchiveExpand do
  use Ecto.Migration

  # The expires_at index is built on the table this migration creates, still
  # empty and unreferenced, so a plain CREATE INDEX blocks nothing; squawk
  # cannot see that the table is new.
  # squawk-ignore: require-concurrent-index-creation

  @moduledoc """
  phase/expand. `crdt_lineage_archive`: a note's Yjs state as it was when
  `Engram.Notes.CrdtCompaction` replaced it with a rebuilt lineage, kept so a
  device still holding that lineage can rebase its unsynced edits exactly
  (`CrdtCompaction.rebase/6`). One row per (note, generation it archives),
  purged after `expires_at` (90 days). Encrypted like `crdt_state`, under
  the user's DEK with AAD bound to the note (the rebase rewrites it in place).

  Tenant-scoped exactly like `note_index_state` (FORCE RLS, tenant policy,
  maintenance bypass). Nothing reads it in the previous release.
  """

  def up do
    # The FK takes SHARE ROW EXCLUSIVE on notes: fail fast, the boot migrator retries.
    execute "SET lock_timeout = '5s'"

    execute """
    CREATE TABLE crdt_lineage_archive (
      note_id uuid NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
      generation bigint NOT NULL,
      user_id uuid NOT NULL,
      vault_id uuid NOT NULL,
      state_ciphertext bytea NOT NULL,
      state_nonce bytea NOT NULL,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      expires_at timestamptz NOT NULL,
      PRIMARY KEY (note_id, generation)
    )
    """

    execute "CREATE INDEX crdt_lineage_archive_expires_at ON crdt_lineage_archive (expires_at)"

    execute "ALTER TABLE crdt_lineage_archive ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE crdt_lineage_archive FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY tenant_isolation_crdt_lineage_archive ON crdt_lineage_archive
      USING (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
      WITH CHECK (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
    """

    execute """
    CREATE POLICY maintenance_all ON crdt_lineage_archive TO engram_maintenance
      USING (true) WITH CHECK (true)
    """

    execute "GRANT SELECT, INSERT, UPDATE, DELETE ON crdt_lineage_archive TO engram_app"

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TABLE IF EXISTS crdt_lineage_archive"
  end
end
