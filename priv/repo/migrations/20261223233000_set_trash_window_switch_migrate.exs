defmodule Engram.Repo.Migrations.SetTrashWindowSwitchMigrate do
  @moduledoc """
  phase/migrate: stores when the 28-day trash window starts (`Engram.Trash`),
  7 days after this runs. Deletions before that moment keep the 30 days their
  owner was told.

  Set here, not in code: each install gets its own moment whenever it
  upgrades, however late the release is. The 7 days cover old nodes that
  still promise 30 during the rollout, or after a rollback of up to a week
  (after a longer one, move the row before releasing again).

  One row in a table without RLS. ON CONFLICT DO NOTHING: a rerun never moves
  the moment. The previous release ignores the row.
  """
  use Ecto.Migration

  def up do
    execute """
    INSERT INTO maintenance_cursors (name, cursor, updated_at)
    VALUES (
      'trash_window_28_days',
      jsonb_build_object('at',
        to_char((now() + interval '7 days') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')),
      now()
    )
    ON CONFLICT (name) DO NOTHING
    """
  end

  def down do
    execute "DELETE FROM maintenance_cursors WHERE name = 'trash_window_28_days'"
  end
end
