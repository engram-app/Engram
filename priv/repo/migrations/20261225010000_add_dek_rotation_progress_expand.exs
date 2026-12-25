Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddDekRotationProgressExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. What a key rotation needs to be finished after it stops
  (#3198):

  - `users.encrypted_dek_pending`: the new key, sealed like
    `encrypted_dek`, saved before the first row is converted. Only on a
    locked user (CHECK).
  - `users.dek_generation`: moves when a rotation starts and when it
    finishes, and at no other time (`dek_version` also moves with the master
    key).
  - `dek_rotation_progress`: one row per user with a rotation under way.
    `slice` numbers its runs, `cursor` is where the current one is,
    `heartbeat_at` tells a live run from a dead one (NULL: stopped cleanly),
    `unreadable` holds ids of rows neither key opens, `file_nonces` what
    opens the file being replaced, and `encrypted_old_dek`
    the retired key, sealed, while the search index is still being repaired.

  Both columns are catalog-only (nullable, or a constant default). The CHECK
  is added NOT VALID and validated apart, so the scan blocks no write. The
  previous release reads and writes none of it. The table is tenant-scoped
  like `upload_links` (FORCE RLS, tenant policy, maintenance bypass).
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE users ADD COLUMN IF NOT EXISTS encrypted_dek_pending bytea",
      "ALTER TABLE users ADD COLUMN IF NOT EXISTS dek_generation bigint NOT NULL DEFAULT 1",
      "ALTER TABLE users DROP CONSTRAINT IF EXISTS users_dek_pending_locked",
      """
      ALTER TABLE users ADD CONSTRAINT users_dek_pending_locked
        CHECK (encrypted_dek_pending IS NULL OR dek_rotation_locked_at IS NOT NULL) NOT VALID
      """,
      "ALTER TABLE users VALIDATE CONSTRAINT users_dek_pending_locked",
      """
      CREATE TABLE IF NOT EXISTS dek_rotation_progress (
        user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
        state text NOT NULL DEFAULT 'sweeping',
        slice bigint NOT NULL DEFAULT 1,
        cursor jsonb NOT NULL DEFAULT '{}',
        unreadable jsonb NOT NULL DEFAULT '{}',
        file_nonces jsonb NOT NULL DEFAULT '{}',
        encrypted_old_dek bytea,
        heartbeat_at timestamptz,
        inserted_at timestamptz NOT NULL DEFAULT now()
      )
      """,
      "ALTER TABLE dek_rotation_progress ENABLE ROW LEVEL SECURITY",
      "ALTER TABLE dek_rotation_progress FORCE ROW LEVEL SECURITY",
      "DROP POLICY IF EXISTS tenant_isolation_dek_rotation_progress ON dek_rotation_progress",
      """
      CREATE POLICY tenant_isolation_dek_rotation_progress ON dek_rotation_progress
        USING (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
        WITH CHECK (user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid))
      """,
      "DROP POLICY IF EXISTS maintenance_all ON dek_rotation_progress",
      """
      CREATE POLICY maintenance_all ON dek_rotation_progress TO engram_maintenance
        USING (true) WITH CHECK (true)
      """,
      "GRANT SELECT, INSERT, UPDATE, DELETE ON dek_rotation_progress TO engram_app"
    ])

    # The shared lock every gated write takes, then the rotation's state. In one
    # plain statement the state would be read with a snapshot taken BEFORE the
    # lock, and miss a rotation that committed in between. In a VOLATILE
    # function each statement has its own snapshot, and it stays one round trip.
    # The key is `RotationGate.write_lock_id/1`, hashed as `Repo.advisory_lock!/1`.
    execute """
    CREATE OR REPLACE FUNCTION dek_write_gate(
      uid uuid, OUT open boolean, OUT locked boolean, OUT generation bigint
    ) LANGUAGE plpgsql VOLATILE SET search_path = '' AS $$
    BEGIN
      open := pg_try_advisory_xact_lock_shared(hashtextextended('dek_writes:' || uid::text, 0));
      SELECT u.dek_rotation_locked_at IS NOT NULL, u.dek_generation
        INTO locked, generation FROM public.users u WHERE u.id = uid;
    END $$
    """

    # Read by the cron that restarts a rotation. Empty but for those users.
    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS users_dek_pending
      ON users (id) WHERE encrypted_dek_pending IS NOT NULL
    """
  end

  def down do
    execute "DROP FUNCTION IF EXISTS dek_write_gate(uuid)"
    execute "DROP INDEX CONCURRENTLY IF EXISTS users_dek_pending"
    execute "DROP TABLE IF EXISTS dek_rotation_progress"
    execute "ALTER TABLE users DROP CONSTRAINT IF EXISTS users_dek_pending_locked"

    alter table(:users) do
      remove_if_exists :encrypted_dek_pending, :binary
      remove_if_exists :dek_generation, :bigint
    end
  end
end
