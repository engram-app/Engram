defmodule Engram.Notes.MaterializationTest do
  use Engram.DataCase, async: true

  alias Engram.Notes
  alias Engram.Notes.Materialization

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())

    %{user: user, vault: vault}
  end

  test "empty vault: no inserts, returns count 0", %{user: user, vault: vault} do
    assert {:ok, %{inserted: 0, existing: 0}} = Materialization.run(user, vault)
  end

  test "inserts missing folder markers for every distinct folder path", %{
    user: user,
    vault: vault
  } do
    {:ok, _} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "a/b/c.md",
          "content" => "c",
          "mtime" => 1.0
        },
        actor: "api"
      )

    {:ok, _} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "x/y.md",
          "content" => "y",
          "mtime" => 2.0
        },
        actor: "api"
      )

    # "a/b/c.md" implies folders "a" and "a/b". "x/y.md" implies "x". = 3 inserts.
    assert {:ok, %{inserted: 3, existing: 0}} = Materialization.run(user, vault)

    {:ok, paths} = Notes.list_explicit_folders(user, vault)
    assert Enum.sort(paths) == ["a", "a/b", "x"]
  end

  test "idempotent re-run reports existing, inserts nothing", %{user: user, vault: vault} do
    {:ok, _} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "a/b/c.md",
          "content" => "c",
          "mtime" => 1.0
        },
        actor: "api"
      )

    {:ok, %{inserted: 2, existing: 0}} = Materialization.run(user, vault)
    assert {:ok, %{inserted: 0, existing: 2}} = Materialization.run(user, vault)
  end

  # A self-host before its folder ledger closes still writes marker rows.
  test "preserves HMAC binding on inserted markers", %{user: user, vault: vault} = ctx do
    :ok = Engram.Fixtures.marker_rows(ctx)

    {:ok, _} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "Projects/notes.md",
          "content" => "x",
          "mtime" => 1.0
        },
        actor: "api"
      )

    {:ok, _} = Materialization.run(user, vault)
    [marker] = Notes.list_folder_markers(user, vault)
    assert marker.folder_hmac != nil
    assert byte_size(marker.folder_hmac) == 32
  end

  test "brings a deleted folder back and counts it as inserted", %{
    user: user,
    vault: vault
  } do
    {:ok, _} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "Projects/notes.md",
          "content" => "x",
          "mtime" => 1.0
        },
        actor: "api"
      )

    # First run materializes the "Projects" folder.
    {:ok, %{inserted: 1, existing: 0}} = Materialization.run(user, vault)

    # Delete the folder out from under us.
    {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "Projects")
    assert {:ok, []} = Notes.list_explicit_folders(user, vault)

    # Re-run: create_folder_marker/3 makes the existing row explicit, and
    # because it returns {:ok, _}, our heuristic counter records it as
    # `inserted: 1` (documented behavior).
    assert {:ok, %{inserted: 1, existing: 0}} = Materialization.run(user, vault)

    assert {:ok, ["Projects"]} = Notes.list_explicit_folders(user, vault)
  end
end
