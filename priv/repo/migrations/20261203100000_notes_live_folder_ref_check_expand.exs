# Shared with 20261111000000; see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.NotesLiveFolderRefCheckExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  require Logger

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand, release Q3 (SQL rework step 9): `notes_live_folder_ref_check`,
  every LIVE note names a folder row. A root note names the vault's root row
  (id = vault id, `Engram.Folders.Rows.root_id/1`). Not a plain NOT NULL:
  tombstones and folder markers keep a NULL reference by design
  (`Engram.DataMigrations.RootRefs`).

  NOT VALID: existing rows are not scanned, new and updated rows are checked
  at once. Q4 validates it. Every note writer sets the reference in this
  release and in every rollback target (root writes are on from 0.90.0; the
  floor is above it), so no writer of any reachable release trips it.

  Behaviour change: the two triggers that NULL a live note's reference to a
  dead folder row (`folders_release_refs`, 20261106100200, and
  `folder_ref_live_only`, 20261107090000) used to leave a drift row the
  drain healed. Now that statement fails with `check_violation` and its
  transaction rolls back (a retry, not a placed-nowhere note). Writers
  move or delete a folder's notes under the vault lock before they retire
  its row (`live_folder_ref_check_test.exs`: folder rename, recursive
  delete, vault delete).
  An existing live row with a NULL reference fails its next UPDATE: the
  deploy precondition is a prod probe showing none (the master plan).

  The ADD takes ACCESS EXCLUSIVE on `notes` for a catalog change only, under
  `LockTimeoutRetry` (5 s `lock_timeout`, a 55P03 retried twice). No DDL
  transaction, so each statement retries alone; rerun-safe (the drop before
  the add). Calls no app module (N-1 gate).
  """

  @add """
  ALTER TABLE notes ADD CONSTRAINT notes_live_folder_ref_check
    CHECK (kind <> 'note' OR deleted_at IS NOT NULL OR folder_ref_id IS NOT NULL) NOT VALID
  """

  @drop "ALTER TABLE notes DROP CONSTRAINT IF EXISTS notes_live_folder_ref_check"

  # `notes_unresolved_folder`'s predicate (20261103130200), verbatim, so the
  # partial index serves the count (0 rows in steady state).
  @unresolved """
  SELECT row_security_active('notes'),
         CASE WHEN NOT row_security_active('notes') THEN
           (SELECT count(*) FROM notes
            WHERE kind = 'note' AND deleted_at IS NULL AND folder_ref_id IS NULL
              AND octet_length(folder_ciphertext) > 16)
         END
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [@drop, @add])
    log_unresolved(repo())
  end

  # The live notes the check refuses on their next UPDATE, logged once so a
  # deploy shows them: those in a folder with no reference. Root notes with
  # a NULL reference are not counted, as no index isolates them (`RootRefs`'
  # daily re-verify probes them per vault). Under FORCE RLS a migrator that
  # does not bypass it sees no row, so it then logs that it cannot count
  # rather than a false 0.
  defp log_unresolved(repo) do
    case repo.query!(@unresolved) do
      %{rows: [[true, _]]} ->
        Logger.info("notes_live_folder_ref_check added; row security hides the NULL count")

      %{rows: [[false, 0]]} ->
        Logger.info("notes_live_folder_ref_check added; 0 live folder notes lack a reference")

      %{rows: [[false, n]]} ->
        Logger.warning(
          "notes_live_folder_ref_check added; #{n} live folder notes lack a reference " <>
            "and fail their next update until the drain fills them"
        )
    end
  end

  def down, do: LockTimeoutRetry.with_lock_timeout(repo(), [@drop])
end
