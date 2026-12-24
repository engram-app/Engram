# Shared helper; see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddChunkPointsNoPointExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: `chunk_points.no_point`, true on a row whose chunk has no
  Qdrant point on purpose (`Engram.Indexing.EmptyPoints`). NULL on every row
  today and after: "the point is there, or it is lost". Nullable, no default:
  ADD COLUMN is catalog-only, no rewrite, no scan. No index: it is only read
  for rows already found by id or by note.

  The previous release ignores the column (its `ChunkPoint` schema does not
  list it) and writes NULL into it. That is safe while the `empty_point_*`
  flags are off; see docs/context/qdrant-empty-points.md for what must hold
  before they go on.

  One pinned connection under a 5 s `lock_timeout`, retried on a lock wait
  (`LockTimeoutRetry`), so the brief ACCESS EXCLUSIVE cannot queue every
  `chunk_points` reader behind a long transaction. Rerun-safe.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE chunk_points ADD COLUMN IF NOT EXISTS no_point boolean"
    ])
  end

  def down do
    alter table(:chunk_points), do: remove_if_exists(:no_point, :boolean)
  end
end
