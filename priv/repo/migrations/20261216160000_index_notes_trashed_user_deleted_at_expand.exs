# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexNotesTrashedUserDeletedAtExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (SQL phase 2, Engram#2996): `notes_trashed_user_deleted_at`,
  the notes a user trashed, by owner then `deleted_at`.

  `Engram.Workers.TrashPurge` discovered on `notes_trashed_deleted_at`
  (`deleted_at` alone) and left owners out with `user_id NOT IN (...)`, so
  a run walked every old trash row of a left-out owner: about 200k rows for
  an owner on a 365-day window with a 200k-note backlog. It now walks the
  owners on this index (one descent per owner, its first entry is its
  oldest trash) and reads each chosen owner's due notes from its own range,
  so the rows a run reads no longer grow with any owner's backlog.

  Same predicate as `notes_trashed_deleted_at` and
  `Engram.Notes.HardDelete.user_trashed/0` (keep the three in step).
  `notes_trashed_deleted_at` is no longer read; dropping it is a later
  contract step.

  Additive: the previous release ignores it. Built CONCURRENTLY by
  `BoundedIndexBuildV2` (110 s budget, SHARE UPDATE EXCLUSIVE, an INVALID
  leftover dropped and rebuilt on the next boot): rerun-safe with no
  operator step.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"notes_trashed_user_deleted_at",
         "ON notes (user_id, deleted_at) " <>
           "WHERE deleted_at IS NOT NULL AND kind = 'note' AND content_hash <> ''"}
      ],
      lock_key: 20_261_216_160_000,
      label: "index_notes_trashed_user_deleted_at"
    )

    MigrationLog.indexes(
      repo(),
      "index_notes_trashed_user_deleted_at",
      ~w(notes_trashed_user_deleted_at),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS notes_trashed_user_deleted_at"
  end
end
