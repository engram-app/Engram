# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexNotesUserIdExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: `notes_user_id_id_index`, a user's notes in id order.
  `Engram.Workers.ReconcileKeywordIndex.page_query/3` reads one page of a
  user's live notes with keyset paging (`WHERE user_id = $1 AND id > $2
  ORDER BY id LIMIT n`). Without it each page walks the primary key past
  every other tenant's rows or sorts, so a page's cost grows with the
  user's note count (review L4).

  Plain (not partial): the page's `kind` and `deleted_at` filters are
  cheap row checks on the rows the index already orders, and a plain
  index also serves other per-user id walks.

  Additive: the previous release ignores it. The CONCURRENTLY build runs
  inside BoundedIndexBuild's budget, under SHARE UPDATE EXCLUSIVE (reads
  and writes go on); a build that outruns it is cancelled and left
  INVALID, the boot raises, and the next boot drops and rebuilds it.
  Rerun-safe with no operator step.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(
      repo(),
      [{"notes_user_id_id_index", "ON notes (user_id, id)"}],
      lock_key: 20_261_208_120_000,
      label: "index_notes_user_id_id"
    )

    MigrationLog.indexes(
      repo(),
      "index_notes_user_id_id",
      ~w(notes_user_id_id_index),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS notes_user_id_id_index"
  end
end
