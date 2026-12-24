# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexObanTrashPurgeOwnerExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: `oban_jobs_trash_purge_owner_user_id_index`, the pending
  `Engram.Workers.TrashPurgeOwner` jobs by owner.

  Every trashed note asks whether its owner has one (`TrashPurgeOwner.arm/1`).
  Without this the lookup reads every owner's pending purge, or for a big
  delete all its sibling jobs, which carry the same `user_id` (review of
  Engram#3316: 17 to 48 ms at 50,000 notes, 0.1 ms with it).

  Partial on that one worker, so no other job pays for it. The predicate must
  match the literals in `TrashPurgeOwner.pending/1` (its test forces a generic
  plan). Additive: the previous release ignores it.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"oban_jobs_trash_purge_owner_user_id_index",
         "ON oban_jobs ((args->>'user_id')) " <>
           "WHERE worker = 'Engram.Workers.TrashPurgeOwner' " <>
           "AND state IN ('scheduled','available','retryable')"}
      ],
      lock_key: 20_261_224_120_000,
      label: "index_oban_trash_purge_owner"
    )

    MigrationLog.indexes(
      repo(),
      "index_oban_trash_purge_owner",
      ~w(oban_jobs_trash_purge_owner_user_id_index),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS oban_jobs_trash_purge_owner_user_id_index"
  end
end
