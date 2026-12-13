# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexNotesReconcileDueV3Expand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (SQL phase 2, T1a, spec A1): `notes_reconcile_due_v3
  (updated_at)`, whose predicate is exactly the fleet reconcile sweep's
  filter (`ReconcileEmbeddings`, no id window, IndexVersions done).

  `notes_reconcile_due_v2` admits every note with `dense_indexed_hash IS
  NULL`, but the sweep's arm is `dense_indexed_hash IS NULL AND index_tier
  IS NULL`: a floor-tier (keyword-only) note is never densely indexed, so it
  sat in v2 forever and every 3-hourly run fetched its heap row only to
  reject it (prod 12-12: 32,945 entries, 14,070 of them floor notes in just
  3 tenants that matched 0 rows; p50 4.1 s, 131 slow lines in 14 days). v3
  holds the truly due notes only; the sweep already states this arm and the
  budget-park clause verbatim, so a generic plan can prove the predicate.

  Write cost: `index_tier` joins an index predicate, so a tier change is no
  longer HOT; tier changes are rare (not in the top 25 notes UPDATEs).

  Additive: 0.113.0 ignores it (the planner picks whichever is cheaper;
  both serve the sweep). v2 is dropped in T2. Built CONCURRENTLY by
  `BoundedIndexBuild` (110 s budget, INVALID leftover dropped and rebuilt,
  rerun-safe).
  """

  @due "kind = 'note' AND deleted_at IS NULL AND " <>
         "(embed_hash IS NULL OR embed_hash <> content_hash OR " <>
         "(dense_indexed_hash IS NULL AND index_tier IS NULL)) AND " <>
         "(embed_budget_parked IS NOT TRUE OR embed_hash IS DISTINCT FROM content_hash)"

  def up do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(
      repo(),
      [{"notes_reconcile_due_v3", "ON notes (updated_at) WHERE " <> @due}],
      lock_key: 20_261_212_130_000,
      label: "index_notes_reconcile_due_v3"
    )

    MigrationLog.indexes(
      repo(),
      "index_notes_reconcile_due_v3",
      ~w(notes_reconcile_due_v3),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS notes_reconcile_due_v3"
  end
end
