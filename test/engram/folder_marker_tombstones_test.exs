defmodule Engram.FolderMarkerTombstonesTest do
  # A folder name can hold one live folder and any number of deleted ones: a
  # rename onto a deleted name moves the old folder in place beside the
  # name's tombstone. Every lookup by name must prefer the live one, else the
  # newest tombstone (#2121: folder delete raised MultipleResultsError).
  # On prod the pair is two `folders` rows; until a self-host's folder ledger
  # closes it is two `kind = 'folder'` marker rows with one folder_hmac.
  use Engram.DataCase, async: true

  alias Engram.{Folders, Notes}

  # The factory user has no DEK, and delete_folder_marker/3 (unlike create)
  # does not mint one, so it needs a user that already holds it.
  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  describe "folder rows" do
    # GateG deleted, then GateF renamed onto it: the staging #2121 pair, as
    # a user makes it (`Folders.delete`, `Folders.rename`).
    defp rename_onto_deleted!(user, vault) do
      {:ok, _} = Notes.create_folder_marker(user, vault, "GateG")
      {:ok, _} = Folders.delete(user, vault, "GateG")
      {:ok, moved} = Notes.create_folder_marker(user, vault, "GateF")
      {:ok, _} = Folders.rename(user, vault, "GateF", "GateG")
      moved
    end

    test "deleting a folder renamed onto a deleted name deletes the live one", ctx do
      rename_onto_deleted!(ctx.user, ctx.vault)
      assert Engram.Fixtures.explicit_folders(ctx.user, ctx.vault) == ["GateG"]

      assert {:ok, :deleted} = Notes.delete_folder_marker(ctx.user, ctx.vault, "GateG")
      assert {:ok, :not_found} = Notes.delete_folder_marker(ctx.user, ctx.vault, "GateG")
      assert Engram.Fixtures.explicit_folders(ctx.user, ctx.vault) == []
    end

    test "re-creating that folder returns the live one, not a new one", ctx do
      moved = rename_onto_deleted!(ctx.user, ctx.vault)

      assert {:ok, folder} = Notes.create_folder_marker(ctx.user, ctx.vault, "GateG")
      assert folder.id == moved.id
      assert Engram.Fixtures.explicit_folders(ctx.user, ctx.vault) == ["GateG"]
    end

    test "re-creating it after its delete brings back the one deleted last", ctx do
      moved = rename_onto_deleted!(ctx.user, ctx.vault)
      {:ok, :deleted} = Notes.delete_folder_marker(ctx.user, ctx.vault, "GateG")

      assert {:ok, revived} = Notes.create_folder_marker(ctx.user, ctx.vault, "GateG")
      assert revived.id == moved.id
      assert Engram.Fixtures.explicit_folders(ctx.user, ctx.vault) == ["GateG"]
    end
  end

  describe "marker rows" do
    setup {Engram.Fixtures, :marker_rows}

    # The same pair as one live GateG marker (the moved GateF row) plus
    # GateG's tombstone.
    defp rename_onto_tombstone!(user, vault) do
      {:ok, _} = Notes.create_folder_marker(user, vault, "GateG")
      {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "GateG")
      {:ok, moved} = Notes.create_folder_marker(user, vault, "GateF")
      {:ok, _} = Notes.rename_folder(user, vault, "GateF", "GateG")
      moved
    end

    test "deleting a folder renamed onto a tombstoned name deletes the live marker", %{
      user: user,
      vault: vault
    } do
      rename_onto_tombstone!(user, vault)

      assert {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "GateG")
      assert {:ok, :not_found} = Notes.delete_folder_marker(user, vault, "GateG")
    end

    test "re-creating that folder returns the live marker, not a new one", %{
      user: user,
      vault: vault
    } do
      moved = rename_onto_tombstone!(user, vault)

      assert {:ok, marker} = Notes.create_folder_marker(user, vault, "GateG")
      assert marker.id == moved.id
      assert marker.deleted_at == nil
    end

    test "with only tombstones, re-create revives the newest one", %{user: user, vault: vault} do
      moved = rename_onto_tombstone!(user, vault)
      {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "GateG")

      assert {:ok, revived} = Notes.create_folder_marker(user, vault, "GateG")
      assert revived.id == moved.id
      assert revived.deleted_at == nil
    end
  end
end
