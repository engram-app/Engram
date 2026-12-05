# Shared helper; see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddChunksDenseHmacExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: `chunks.dense_hmac` and its `chunk_points` twin (#2655).
  The leading 16 hex chars of the chunk's dense body key: the HMAC of its
  dense input without the title and heading breadcrumb, under the model of
  the vector the point holds. A chunk whose title or heading changed but
  whose body did not keeps that vector (no Voyage call) through it.

  Nullable, no default, no backfill: ADD COLUMN is catalog-only, no rewrite,
  no scan. No index: it is read only with the note's own rows. Rows written
  before stay NULL until their note's next index pass writes them; a NULL
  only means "no kept vector by body", the behaviour before this column.
  The previous release ignores both columns (its schemas do not list them)
  and writes NULL, which reads as that same miss.

  One pinned connection under a 5 s `lock_timeout`, retried on a lock wait
  (`LockTimeoutRetry`), so the brief ACCESS EXCLUSIVE cannot queue every
  reader behind a long transaction. Rerun-safe.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE chunks ADD COLUMN IF NOT EXISTS dense_hmac text",
      "ALTER TABLE chunk_points ADD COLUMN IF NOT EXISTS dense_hmac text"
    ])
  end

  def down do
    alter table(:chunk_points), do: remove_if_exists(:dense_hmac, :text)
    alter table(:chunks), do: remove_if_exists(:dense_hmac, :text)
  end
end
