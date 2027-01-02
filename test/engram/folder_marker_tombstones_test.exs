defmodule Engram.FolderMarkerTombstonesTest do
  # A folder name can hold one live folder and any number of deleted ones: a
  # rename onto a deleted name moves the old folder in place beside the
  # name's tombstone. Every lookup by name must prefer the live one, else the
  # newest tombstone (#2121: folder delete raised MultipleResultsError).
  # The pair is two `folders` rows, or, where an older release wrote them, two
  # `kind = 'folder'` marker rows with one folder_hmac.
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

  describe "marker rows an older release wrote" do
    # The same pair as one live GateG marker (the moved GateF row) plus
    # GateG's tombstone.
    defp rename_onto_tombstone!(user, vault) do
      Engram.Fixtures.insert_marker!(user, vault, "GateG")
      {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "GateG")
      moved = Engram.Fixtures.insert_marker!(user, vault, "GateF")
      {:ok, _} = Notes.rename_folder(user, vault, "GateF", "GateG")
      moved
    end

    test "deleting a folder renamed onto a tombstoned name deletes the live marker", %{
      user: user,
      vault: vault
    } do
      moved = rename_onto_tombstone!(user, vault)
      assert Engram.Fixtures.live_markers(user, vault) == ["GateG"]

      assert {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "GateG")
      assert Engram.Fixtures.raw_note!(moved.id).deleted_at
      assert Engram.Fixtures.explicit_folders(user, vault) == []
      assert {:ok, :not_found} = Notes.delete_folder_marker(user, vault, "GateG")
    end

    test "re-creating that folder changes nothing", %{user: user, vault: vault} do
      rename_onto_tombstone!(user, vault)

      assert {:ok, _} = Notes.create_folder_marker(user, vault, "GateG")
      assert Engram.Fixtures.live_markers(user, vault) == ["GateG"]
      assert Engram.Fixtures.explicit_folders(user, vault) == ["GateG"]
    end

    test "with only tombstones, re-create lists the folder and revives no marker", ctx do
      %{user: user, vault: vault} = ctx
      rename_onto_tombstone!(user, vault)
      {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "GateG")

      assert {:ok, _} = Notes.create_folder_marker(user, vault, "GateG")
      assert Engram.Fixtures.live_markers(user, vault) == []
      assert Engram.Fixtures.explicit_folders(user, vault) == ["GateG"]
    end
  end
end
