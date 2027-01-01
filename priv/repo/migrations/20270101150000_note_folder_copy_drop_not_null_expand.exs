# squawk-ignore: ban-drop-not-null
# DROP NOT NULL is metadata-only in Postgres: no table rewrite, no scan, one
# brief ACCESS EXCLUSIVE lock under LockTimeoutRetry's 5 s lock_timeout. N-1
# safe: the previous release writes both columns on every note, and reads a
# row without them (it rewrites them on that row's next save). The marker is
# per-rule and per-file, so this file holds only this one statement.

# Shared with 20261111000000; see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.NoteFolderCopyDropNotNullExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand, Engram#3052: `notes.folder_ciphertext` and `folder_nonce`
  become nullable, so a note write can leave out its copy of the folder (the
  folder is the `folders` row `folder_ref_id` names). Nothing writes NULL
  until the `folder_copy_write_stop` flag is turned on
  (`Engram.Notes.FolderCopy`). A folder marker keeps its envelope: its writers
  require it. Rerun-safe. Calls no app module (N-1 gate).
  """

  @sql "ALTER TABLE notes ALTER COLUMN folder_ciphertext DROP NOT NULL, " <>
         "ALTER COLUMN folder_nonce DROP NOT NULL"

  def up, do: LockTimeoutRetry.with_lock_timeout(repo(), [@sql])

  # Stays nullable: SET NOT NULL would fail on a note saved without a copy.
  def down, do: :ok
end
