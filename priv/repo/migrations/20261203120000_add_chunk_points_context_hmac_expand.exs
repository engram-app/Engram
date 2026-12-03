# Shared helper; see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddChunkPointsContextHmacExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: `chunk_points.context_hmac`, step 1 of retiring `chunks`
  (the 3-release plan in the workspace's prod-db-storage-audit-2026-11-29,
  Item 3). Same type as `chunks.context_hmac` (`text`, the 64-char hex
  chunk fingerprint, 20260909120000). Nullable, no default: ADD COLUMN is
  catalog-only, no rewrite, no scan. No index: nothing queries BY it.

  This release dual-writes it from every writer and clear of
  `chunks.context_hmac` (`Engram.Indexing.ChunkRows`), and the
  `ChunkPoints` DataMigration copies it onto rows written before. Nothing
  reads it yet. The previous release ignores the column (its `ChunkPoint`
  schema does not list it) and writes NULL into it.

  One pinned connection under a 5 s `lock_timeout`, retried on a lock
  wait (`LockTimeoutRetry`), so the brief ACCESS EXCLUSIVE cannot queue
  every `chunk_points` reader behind a long transaction. Rerun-safe.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE chunk_points ADD COLUMN IF NOT EXISTS context_hmac text"
    ])
  end

  def down do
    alter table(:chunk_points), do: remove_if_exists(:context_hmac, :text)
  end
end
