# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexTrashPageExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (Engram#3347): `notes_trashed_vault_page` and
  `attachments_trashed_vault_page`, one vault's trash in the order the web
  Trash page lists it (`Engram.Trash.Items.list/3`), newest first by a
  backward scan.

  No index had both the vault and the time. A notes page walked the owner's
  trash in every vault (`notes_trashed_user_deleted_at`) or read and sorted
  all of the vault's (`notes_folder_ref_dead_id`), and an attachments page
  could walk the whole table's (`attachments_blob_gc_tombstones_index`): in
  the measured cases 50,000 and 200,000 rows read and thrown away per page.

  The predicates are the page's own (`Engram.Notes.HardDelete.only_trashed/1`
  and `Engram.Attachments.only_trashed/1`; keep them in step). The
  attachments one leaves out `blob_gc_claimed_at IS NULL`: a claim lasts
  minutes, and an index on it would be written twice more per cleanup.

  Additive: the previous release ignores them. Built CONCURRENTLY by
  `BoundedIndexBuildV2` (110 s budget, SHARE UPDATE EXCLUSIVE, an INVALID
  leftover dropped and rebuilt on the next boot): rerun-safe with no
  operator step.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"notes_trashed_vault_page",
         "ON notes (vault_id, deleted_at, id) " <>
           "WHERE deleted_at IS NOT NULL AND kind = 'note' AND content_hash <> ''"},
        {"attachments_trashed_vault_page",
         "ON attachments (vault_id, deleted_at, id) " <>
           "WHERE deleted_at IS NOT NULL AND storage_key IS NOT NULL"}
      ],
      lock_key: 20_261_228_140_000,
      label: "index_trash_page"
    )

    MigrationLog.indexes(
      repo(),
      "index_trash_page",
      ~w(notes_trashed_vault_page attachments_trashed_vault_page),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS notes_trashed_vault_page"
    execute "DROP INDEX CONCURRENTLY IF EXISTS attachments_trashed_vault_page"
  end
end
