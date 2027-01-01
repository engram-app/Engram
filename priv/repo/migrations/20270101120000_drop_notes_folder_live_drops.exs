# safety_assured: "Raw SQL because Engram.Release.IndexContract runs these @statements as a boot step (up is a no-op): one index drop (CONCURRENTLY, no table lock), only after notes_folder_ref_live_id (20261111020300) is valid."

defmodule Engram.Repo.Migrations.DropNotesFolderLiveDrops do
  @moduledoc """
  phase/contract, SQL phase 2 T4b (Engram#3054): drops `notes_folder_live`,
  `(vault_id, folder_id) INCLUDE (id, user_id)` over live notes.

  Its one reader, the folder filter of `Engram.Search.NoteFilter`, moved to
  `folder_ref_id` (R9.5 step 3). Since release Q2 a note stores no
  `folder_hmac`, so its `folder_id` is NULL and the index holds nothing a
  lookup could find. A plan that used it to walk a vault's live notes has
  `notes_folder_ref_live_id`: same predicate, same leading column, and it
  covers `id` and `user_id` too.

  Not dropped: `notes_folder` and `notes_folder_marker` (folder marker rows
  are still looked up by `folder_id`, `Engram.Notes.Keys`), and the two
  `folder_hmac` indexes (the same lookups while `note_split` is open).

  `up` is a no-op guard. The SQL is `@statements`, run after the migrations
  by `Engram.Release.IndexContract` version 2, which parses this file and
  never loads it. `down` recreates the index.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Plain string literals: the boot step parses them
  # (`Engram.Release.BootStep.migration_statements/1`).
  @statements ["DROP INDEX CONCURRENTLY IF EXISTS notes_folder_live"]

  def up, do: :ok

  def down do
    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_folder_live ON notes (vault_id, folder_id)
      INCLUDE (id, user_id) WHERE deleted_at IS NULL AND kind = 'note'
    """
  end

  def statements, do: @statements
end
