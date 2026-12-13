# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexChunkPointsPointIdCoverExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (SQL phase 2, T1a, spec A5): UNIQUE `chunk_points_point_id_cover
  (point_id) INCLUDE (note_id, user_id)`.

  `OrphanSweep`'s `PointIds.chunk_page/3` walks every `chunk_points` row in
  `point_id` order and reads `note_id` and `user_id`. On `chunk_points_pkey`
  each entry is a random heap read (heap order is unrelated to `point_id`):
  ~60 s a day, the top statement by total time (418 s a week). Covered, the
  walk reads sequential index pages only.

  UNIQUE because T2 swaps `chunk_points_pkey` onto it (`ADD CONSTRAINT ...
  PRIMARY KEY USING INDEX`). It cannot fail on existing rows: the primary
  key holds the same column.

  Additive: 0.113.0 ignores it. Built CONCURRENTLY (`BoundedIndexBuildV2`,
  the UNIQUE form of `BoundedIndexBuild`: 110 s budget, INVALID leftover
  dropped and rebuilt, rerun-safe).
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"chunk_points_point_id_cover", "ON chunk_points (point_id) INCLUDE (note_id, user_id)",
         :unique}
      ],
      lock_key: 20_261_212_130_200,
      label: "index_chunk_points_point_id_cover"
    )

    MigrationLog.indexes(
      repo(),
      "index_chunk_points_point_id_cover",
      ~w(chunk_points_point_id_cover),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS chunk_points_point_id_cover"
  end
end
