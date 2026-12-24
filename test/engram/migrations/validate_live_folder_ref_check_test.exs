defmodule Engram.Migrations.ValidateLiveFolderRefCheckTest do
  @moduledoc """
  Migration 20261204100000 (release Q3 contract) validates
  `notes_live_folder_ref_check`. A database with a live note that still has
  a NULL `folder_ref_id` (a self-host DB nobody probed) must still boot:
  the migration completes, the check stays NOT VALID, and a warning says so.
  Runs in the sandbox (VALIDATE needs no transaction-free connection), so
  the catalog change rolls back with the test.
  """
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Notes

  @file_name "20261204100000_notes_live_folder_ref_check_validate_contract.exs"
  @version 99_999_999_999_981

  defp validated? do
    %{rows: [[v]]} =
      Repo.query!(
        "SELECT convalidated FROM pg_constraint " <>
          "WHERE conrelid = 'notes'::regclass AND conname = 'notes_live_folder_ref_check'"
      )

    v
  end

  defp migrate! do
    mod = Engram.MigrationFile.load!(@file_name)
    capture_log(fn -> Ecto.Migrator.up(Repo, @version, mod, log: false) end)
  end

  # The suite's own migrate already ran this migration: put the check back
  # as the expand migration left it (dropped and re-added NOT VALID in the
  # sandbox, so it rolls back with the test).
  defp not_valid! do
    Engram.LegacyNullRefs.allow!()

    Repo.query!(
      "ALTER TABLE notes ADD CONSTRAINT notes_live_folder_ref_check CHECK " <>
        "(kind <> 'note' OR deleted_at IS NOT NULL OR folder_ref_id IS NOT NULL) NOT VALID"
    )
  end

  test "a clean database ends with the check validated" do
    not_valid!()
    refute validated?()
    migrate!()
    assert validated?()
  end

  test "a live note with a NULL reference: the migration completes, the check stays NOT VALID" do
    # A live note with no folder row only exists with a stored path.
    Engram.Fixtures.keyed_writes!()
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Q3v", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "A/n.md", "content" => "x"}, actor: "api")

    # A row an earlier release wrote, under the NOT VALID check (which only
    # checks new rows: NULL it with the check lifted, then put it back).
    Engram.LegacyNullRefs.allow!()

    Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [
      Ecto.UUID.dump!(note.id)
    ])

    not_valid!()
    refute validated?()

    log = migrate!()

    refute validated?()
    assert log =~ "notes_live_folder_ref_check"
    assert log =~ "validated false"

    assert Repo.query!("SELECT count(*) FROM schema_migrations WHERE version = $1", [@version]).rows ==
             [[1]]
  end
end
