defmodule Engram.Repo.Migrations.CreatePluginRefusalsExpand do
  use Ecto.Migration

  # The unique index is built on the table this migration creates, still empty
  # and unreferenced; squawk cannot see that the table is new.
  # squawk-ignore: require-concurrent-index-creation

  @moduledoc """
  phase/expand. `plugin_refusals`: one row per user and plugin floor that
  refused them (`Engram.PluginRefusals`, #3373): when the refusals began, the
  latest one, and whether the "update your plugin" email went out.

  Tenant-scoped like `attachment_reseals` (FORCE RLS, tenant policy,
  maintenance bypass). Nothing reads it in the previous release. Additive only.
  """

  def up do
    execute "SET lock_timeout = '5s'"

    execute """
    CREATE TABLE IF NOT EXISTS plugin_refusals (
      id uuid PRIMARY KEY DEFAULT uuidv7(),
      user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      floor text NOT NULL,
      plugin_version text,
      first_refused_at timestamptz NOT NULL,
      last_refused_at timestamptz NOT NULL,
      due_at timestamptz,
      email_queued_at timestamptz
    )
    """

    # Once per user and floor, and the users foreign key.
    execute """
    CREATE UNIQUE INDEX IF NOT EXISTS plugin_refusals_user_id_floor
      ON plugin_refusals (user_id, floor)
    """

    execute "ALTER TABLE plugin_refusals ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE plugin_refusals FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY tenant_isolation_plugin_refusals ON plugin_refusals
      USING (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
      WITH CHECK (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
    """

    execute """
    CREATE POLICY maintenance_all ON plugin_refusals TO engram_maintenance
      USING (true) WITH CHECK (true)
    """

    execute "GRANT SELECT, INSERT, UPDATE, DELETE ON plugin_refusals TO engram_app"

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TABLE IF EXISTS plugin_refusals"
  end
end
