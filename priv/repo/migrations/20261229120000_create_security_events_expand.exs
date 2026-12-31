defmodule Engram.Repo.Migrations.CreateSecurityEventsExpand do
  use Ecto.Migration

  # The indexes are built on the table this migration creates, still empty and
  # unreferenced; squawk cannot see that the table is new.
  # squawk-ignore: require-concurrent-index-creation

  @moduledoc """
  phase/expand. `security_events`: what got access to an account and what lost
  it (`Engram.SecurityEvents`, #855), one row per change, kept 90 days.

  Tenant-scoped like `plugin_refusals` (FORCE RLS, tenant policy, maintenance
  bypass). Nothing reads it in the previous release. Additive only.
  """

  def up do
    execute "SET lock_timeout = '5s'"

    execute """
    CREATE TABLE IF NOT EXISTS security_events (
      id uuid PRIMARY KEY DEFAULT uuidv7(),
      user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      kind text NOT NULL,
      metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at timestamptz NOT NULL DEFAULT now()
    )
    """

    # A user's page, newest first (read backwards), and the users foreign key.
    execute """
    CREATE INDEX IF NOT EXISTS security_events_user_page
      ON security_events (user_id, inserted_at, id)
    """

    # The retention prune, across users.
    execute """
    CREATE INDEX IF NOT EXISTS security_events_inserted_at
      ON security_events (inserted_at)
    """

    execute "ALTER TABLE security_events ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE security_events FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY tenant_isolation_security_events ON security_events
      USING (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
      WITH CHECK (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
    """

    execute """
    CREATE POLICY maintenance_all ON security_events TO engram_maintenance
      USING (true) WITH CHECK (true)
    """

    execute "GRANT SELECT, INSERT, UPDATE, DELETE ON security_events TO engram_app"

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TABLE IF EXISTS security_events"
  end
end
