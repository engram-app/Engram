# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexNoteLinksBasenameSourceExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  # #2523 S5 item 5 (#3060): a folder-rename page reads the linking notes of
  # the moved basenames in `source_note_id` order from a cursor. With the id
  # in the index the cursor bounds the descent; without it every edge to the
  # basename is read and filtered on each page. The new index has the old one
  # as its prefix, so every other reader (and a rolled-back release) is served
  # by it. Built before the old one goes.
  @new {"note_links_basename_source_idx",
        "ON note_links (user_id, vault_id, target_basename_hmac, source_note_id)"}
  @old {"note_links_basename_idx", "ON note_links (user_id, vault_id, target_basename_hmac)"}

  def up, do: swap(@new, @old)
  def down, do: swap(@old, @new)

  defp swap({name, _} = build, {drop, _}) do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(repo(), [build],
      lock_key: 20_261_222_114_000,
      label: "index_note_links_basename_source"
    )

    # Not `execute/1`: that is queued until `up/0` returns.
    repo().query!("DROP INDEX CONCURRENTLY IF EXISTS #{drop}", [], timeout: :infinity)
    MigrationLog.indexes(repo(), "index_note_links_basename_source", [name], started)
  end
end
