# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexAttachmentsWholeLiveExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. `attachments_whole_live`: the live format 1 attachments, by
  id, for the re-seal's walk (`Engram.DataMigrations.AttachmentReseal`).
  Nothing writes format 1 any more, so it only shrinks, and a finished
  re-seal's daily check reads an empty index instead of the whole table.

  INCLUDE (user_id): the RLS policy reads it. Built concurrently inside
  BoundedIndexBuild's budget; a rerun rebuilds an unfinished one.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(
      repo(),
      [
        {"attachments_whole_live",
         "ON attachments (id) INCLUDE (user_id) " <>
           "WHERE encryption_version = 1 AND deleted_at IS NULL"}
      ],
      lock_key: 20_261_225_120_100,
      label: "index_attachments_whole_live"
    )

    MigrationLog.indexes(
      repo(),
      "index_attachments_whole_live",
      ~w(attachments_whole_live),
      started
    )
  end

  def down, do: execute("DROP INDEX CONCURRENTLY IF EXISTS attachments_whole_live")
end
