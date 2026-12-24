defmodule Engram.Repo.Migrations.DropNotesTrashedDeletedAtContract do
  use Ecto.Migration

  # phase/contract: drops `notes_trashed_deleted_at` (20261204110000), every
  # owner's trash by `deleted_at` (Engram#3312).
  #
  # `notes_trashed_user_deleted_at` (20261216160000) has the same predicate
  # with `user_id` in front and serves both reads of the only reader,
  # `Engram.Workers.TrashPurge` (`walk/2`, `take/4`), since Engram#2996. On
  # stale row estimates the planner still picked this one for `take/4` and
  # filtered through other owners' trash: 186 buffers instead of 3.
  #
  # Rollback: a release from Engram#2996 on reads the other index. An older
  # one purges correctly but scans the tombstones; `down` rebuilds the index.
  #
  # DROP INDEX CONCURRENTLY cannot run in a transaction: one pinned
  # connection so the statement_timeout lands on the dropping session, as in
  # 20261203110100. A boot that meets a long transaction fails after 60 s and
  # the next boot reruns IF EXISTS.

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up, do: bounded("DROP INDEX CONCURRENTLY IF EXISTS notes_trashed_deleted_at")

  def down do
    bounded(
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_trashed_deleted_at ON notes (deleted_at) " <>
        "WHERE deleted_at IS NOT NULL AND kind = 'note' AND content_hash <> ''"
    )
  end

  defp bounded(sql) do
    repo().checkout(
      fn ->
        repo().query!("SET statement_timeout = '60s'")

        try do
          repo().query!(sql, [], timeout: 65_000)
        after
          repo().query!("RESET statement_timeout")
        end
      end,
      timeout: 70_000
    )
  end
end
