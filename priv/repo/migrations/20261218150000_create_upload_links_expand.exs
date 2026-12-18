defmodule Engram.Repo.Migrations.CreateUploadLinksExpand do
  use Ecto.Migration

  # Every index is built on the table this migration creates, still empty
  # and unreferenced, so a plain CREATE INDEX blocks nothing; squawk cannot
  # see that the table is new.
  # squawk-ignore: require-concurrent-index-creation

  @moduledoc """
  phase/expand. `upload_links` (spec
  `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md` section 4.1):
  a scoped, single-use upload capability an MCP tool mints. A row holds the
  vault, the destination folder (encrypted under the user's DEK, never in
  clear), file and byte limits with live counters, the redeem deadline,
  the redeemed session's absolute and idle caps, the issuing credential
  (grant or API key; deleting the API key deletes its links) and `purge_after`, when the hourly expiry sweep may
  delete it. The `import` columns (`sources_ct`, `sources_nonce`,
  `results`, `files_key`) are the spec's data model for the later ChatGPT
  import layer; nothing writes them yet.

  Only hashes of the link and session tokens are stored. Tenant-scoped
  exactly like `crdt_lineage_archive` (FORCE RLS, tenant policy,
  maintenance bypass): every token carries its owner's id, so each lookup
  runs under that tenant and needs no discovery role.

  Nothing reads it in the previous release; the feature is behind the
  default-off `mcp_upload_links` flag. Additive only.
  """

  def up do
    execute "SET lock_timeout = '5s'"

    execute """
    CREATE TABLE IF NOT EXISTS upload_links (
      id uuid PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      vault_id uuid NOT NULL REFERENCES vaults(id) ON DELETE CASCADE,
      kind text NOT NULL CHECK (kind IN ('page', 'import')),
      token_hash text,
      session_hash text,
      folder_ciphertext bytea NOT NULL,
      folder_nonce bytea NOT NULL,
      max_bytes bigint NOT NULL CHECK (max_bytes >= 0),
      max_files integer NOT NULL CHECK (max_files >= 0),
      used_bytes bigint NOT NULL DEFAULT 0,
      used_files integer NOT NULL DEFAULT 0,
      expires_at timestamptz NOT NULL,
      redeemed_at timestamptz,
      session_expires_at timestamptz,
      last_used_at timestamptz,
      grant_id uuid,
      api_key_id uuid REFERENCES api_keys(id) ON DELETE CASCADE,
      sources_ct bytea,
      sources_nonce bytea,
      results jsonb,
      files_key text,
      purge_after timestamptz NOT NULL,
      inserted_at timestamptz NOT NULL DEFAULT now()
    )
    """

    execute "CREATE UNIQUE INDEX IF NOT EXISTS upload_links_token_hash ON upload_links (token_hash)"

    execute "CREATE UNIQUE INDEX IF NOT EXISTS upload_links_session_hash ON upload_links (session_hash)"

    execute "CREATE INDEX IF NOT EXISTS upload_links_purge_after ON upload_links (purge_after)"

    # Plain, not partial: it also covers the users foreign key (the
    # unindexed-FK lint), and the unredeemed-link count reads a handful of
    # rows per user through it.
    execute "CREATE INDEX IF NOT EXISTS upload_links_user_id ON upload_links (user_id)"
    execute "CREATE INDEX IF NOT EXISTS upload_links_vault_id ON upload_links (vault_id)"

    execute "CREATE INDEX IF NOT EXISTS upload_links_api_key_id ON upload_links (api_key_id)"

    execute """
    CREATE UNIQUE INDEX IF NOT EXISTS upload_links_files_key ON upload_links (user_id, files_key)
      WHERE kind = 'import'
    """

    execute "ALTER TABLE upload_links ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE upload_links FORCE ROW LEVEL SECURITY"

    execute "DROP POLICY IF EXISTS tenant_isolation_upload_links ON upload_links"

    execute """
    CREATE POLICY tenant_isolation_upload_links ON upload_links
      USING (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
      WITH CHECK (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
    """

    execute "DROP POLICY IF EXISTS maintenance_all ON upload_links"

    execute """
    CREATE POLICY maintenance_all ON upload_links TO engram_maintenance
      USING (true) WITH CHECK (true)
    """

    execute "GRANT SELECT, INSERT, UPDATE, DELETE ON upload_links TO engram_app"

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TABLE IF EXISTS upload_links"
  end
end
