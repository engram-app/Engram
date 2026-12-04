# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexNotesTrashedDeletedAtExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: `notes_trashed_deleted_at`, the notes a user trashed, by
  `deleted_at`. `Engram.Workers.TrashPurge` reads the oldest first past its
  30-day cutoff (`ORDER BY deleted_at LIMIT`), so a run reads only the rows
  it may purge. Without it the read was a scan of every tombstone.

  The predicate is the purge's: `kind = 'note'` (no folder markers) and
  `content_hash <> ''`, which leaves out the tombstones a rename mints for
  the old path (`Engram.Notes.rename_note/5`, the folder rename cascade):
  those are fresh rows with `content_hash = ''`, while a user delete is an
  UPDATE that keeps the note's real hash. So the never-purged rename
  tombstones cannot pile up in the oldest range the run walks.

  `deleted_at` is set once per delete and never on a content save, so no
  save stops being heap-only. One entry per trashed note.

  Additive: the previous release ignores it. The CONCURRENTLY build runs
  inside BoundedIndexBuild's 110 s budget, under SHARE UPDATE EXCLUSIVE
  (reads and writes go on); a build that outruns it is cancelled and left
  INVALID, the boot raises, and the next boot drops and rebuilds it.
  Rerun-safe with no operator step.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(
      repo(),
      [
        {"notes_trashed_deleted_at",
         "ON notes (deleted_at) " <>
           "WHERE deleted_at IS NOT NULL AND kind = 'note' AND content_hash <> ''"}
      ],
      lock_key: 20_261_203_130_000,
      label: "index_notes_trashed_deleted_at"
    )

    MigrationLog.indexes(
      repo(),
      "index_notes_trashed_deleted_at",
      ~w(notes_trashed_deleted_at),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS notes_trashed_deleted_at"
  end
end
