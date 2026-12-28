defmodule Engram.Repo.Migrations.CreateDeletedClerkIdsExpand do
  use Ecto.Migration

  # The index is built on the table this migration creates, still empty and
  # unreferenced; squawk cannot see that the table is new.
  # squawk-ignore: require-concurrent-index-creation

  @moduledoc """
  phase/expand. `deleted_clerk_ids`: which Clerk ids may not create a user, and
  until when (`Engram.Accounts.DeletedIdentities`, #2893).

  A keyed hash and an end time, nothing else. No user id, so no tenant policy:
  the user it belonged to is gone, and the lookup runs before any tenant is
  known. Nothing reads it in the previous release. Additive only.
  """

  def up do
    execute "SET lock_timeout = '5s'"

    execute """
    CREATE TABLE IF NOT EXISTS deleted_clerk_ids (
      id_hash text PRIMARY KEY,
      expires_at timestamptz NOT NULL
    )
    """

    # The hourly prune deletes by end time.
    execute """
    CREATE INDEX IF NOT EXISTS deleted_clerk_ids_expires_at
      ON deleted_clerk_ids (expires_at)
    """

    execute "GRANT SELECT, INSERT, UPDATE, DELETE ON deleted_clerk_ids TO engram_app"

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TABLE IF EXISTS deleted_clerk_ids"
  end
end
