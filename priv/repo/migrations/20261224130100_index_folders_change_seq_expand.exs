# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexFoldersChangeSeqExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  `folders_change_seq`: a vault's folder rows in change order, for the paged
  tree's changes read (spec 2026-12-24). It holds deleted rows too: a deletion
  is a change. Partial on a set `change_seq`, so it starts empty and the build
  reads the table once and writes nothing.

  INCLUDE (user_id): the RLS policy reads it. Built concurrently inside
  BoundedIndexBuild's budget; a rerun rebuilds an unfinished one.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(
      repo(),
      [
        {"folders_change_seq",
         "ON folders (vault_id, change_seq, id) INCLUDE (user_id) " <>
           "WHERE change_seq IS NOT NULL"}
      ],
      lock_key: 20_261_224_100_100,
      label: "index_folders_change_seq"
    )

    MigrationLog.indexes(repo(), "index_folders_change_seq", ~w(folders_change_seq), started)
  end

  def down, do: execute("DROP INDEX CONCURRENTLY IF EXISTS folders_change_seq")
end
