# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexChunkPointsNotePositionCoverExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (SQL phase 2, T1a, spec A3): UNIQUE `chunk_points_note_position_cover
  (note_id, position) INCLUDE (user_id, token_count, char_end)`.

  Every tenant read of `chunk_points` runs under RLS (`user_id = tenant`).
  `chunk_points_note_id_position_index` has no `user_id`, so the policy is
  checked on the heap row of every entry: the exact point count
  (`Indexing.point_count/2`, `exact: true`) fetched all ~240k heap rows of
  the biggest tenant, 10-14 s inside an embed pass (25 slow lines in 14
  days, p50 10.3 s). With `user_id` in the index the leakproof `uuid_eq`
  policy qual is checked on the index entry
  (docs/context/rls-leakproof-index-quals.md), so the count is index-only.
  `token_count` and `char_end` are carried for the budget sweep's per-note
  lateral (`ReconcileEmbeddings.budget_notes/2`).

  UNIQUE, as the old index is (20261021170000): the `chunk_points` insert
  has no `on_conflict`, so this key is the only guard against a duplicate
  position, and it must stay one once T2 drops the old index. It cannot
  fail on existing rows: the old unique index holds the same key columns
  (NULL `position`s are distinct in both).

  Additive: 0.113.0 ignores it. The old index is dropped in T2. Built
  CONCURRENTLY (`BoundedIndexBuildV2`, the UNIQUE form of
  `BoundedIndexBuild`: 110 s budget, INVALID leftover dropped and rebuilt,
  rerun-safe).
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"chunk_points_note_position_cover",
         "ON chunk_points (note_id, position) INCLUDE (user_id, token_count, char_end)", :unique}
      ],
      lock_key: 20_261_212_130_100,
      label: "index_chunk_points_note_position_cover"
    )

    MigrationLog.indexes(
      repo(),
      "index_chunk_points_note_position_cover",
      ~w(chunk_points_note_position_cover),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS chunk_points_note_position_cover"
  end
end
