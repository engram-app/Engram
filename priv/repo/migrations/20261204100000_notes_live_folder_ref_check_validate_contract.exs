# Shared with other migrations; see the file for why it is not in lib/.
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.NotesLiveFolderRefCheckValidateContract do
  use Ecto.Migration

  alias Engram.Repo.Migrations.MigrationLog

  require Logger

  @moduledoc """
  phase/contract, release Q3 (SQL rework step 9): validates
  `notes_live_folder_ref_check`, added NOT VALID by 20261203100000. Prod
  had 0 violating rows (0 of 210,653 live notes with a NULL
  `folder_ref_id`, 2026-12-04); self-host databases are unknown.

  VALIDATE scans `notes` under SHARE UPDATE EXCLUSIVE: reads and writes
  continue, only other DDL and VACUUM wait. It runs in a DO block that
  traps `check_violation` (a live note with a NULL reference) and
  `query_canceled` (the 60 s statement_timeout) and `lock_not_available` (a
  server-wide lock_timeout on a self-host), so such a database keeps
  the check NOT VALID and still boots. New and updated rows are checked
  either way; NOT VALID only means old rows were not proven. One line
  says which (`validated true/false`), shipped to Loki.

  No DDL transaction, one pinned connection so the statement_timeout lands
  on the validating session (as 20261203110100). Calls no app module (N-1
  gate).
  """

  @disable_ddl_transaction true
  @disable_migration_lock true

  @validate """
  DO $$
  BEGIN
    ALTER TABLE notes VALIDATE CONSTRAINT notes_live_folder_ref_check;
  EXCEPTION WHEN check_violation OR query_canceled OR lock_not_available THEN
    RAISE WARNING 'notes_live_folder_ref_check left NOT VALID: %', SQLERRM;
  END
  $$
  """

  @validated """
  SELECT convalidated FROM pg_constraint
  WHERE conrelid = 'notes'::regclass AND conname = 'notes_live_folder_ref_check'
  """

  def up do
    started = MigrationLog.now()

    repo().checkout(
      fn ->
        repo().query!("SET statement_timeout = '60s'")

        try do
          repo().query!(@validate, [], timeout: 65_000)
        after
          repo().query!("RESET statement_timeout")
        end
      end,
      timeout: 70_000
    )

    %{rows: [[validated]]} = repo().query!(@validated)

    unless validated do
      Logger.warning(
        "notes_live_folder_ref_check validated false: a live note has a NULL " <>
          "folder_ref_id or the scan timed out; new writes are still checked",
        category: :boot,
        loki_ship: true
      )
    end

    MigrationLog.done(
      "20261204100000 notes_live_folder_ref_check",
      [validated: validated],
      started
    )
  end

  # A validated check stays validated: nothing to undo.
  def down, do: :ok
end
