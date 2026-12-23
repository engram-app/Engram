defmodule Engram.NotesFolderMarkerTest do
  use Engram.DataCase, async: true

  alias Engram.Notes

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  # A self-host before its folder ledger closes.
  describe "marker rows" do
    setup {Engram.Fixtures, :marker_rows}

    test "create writes a kind='folder' row with encrypted folder name", %{
      user: user,
      vault: vault
    } do
      assert {:ok, marker} = Notes.create_folder_marker(user, vault, "Projects/Active")

      assert marker.kind == "folder"
      assert marker.folder == "Projects/Active"
      assert is_binary(marker.folder_ciphertext)
      assert is_binary(marker.folder_nonce)
      assert is_binary(marker.folder_hmac)
      assert is_nil(marker.path_ciphertext)
      assert is_nil(marker.content_ciphertext)
      assert is_nil(marker.title_ciphertext)
      assert is_nil(marker.tags_ciphertext)
    end

    test "delete soft-deletes the row, re-create undeletes it", %{user: user, vault: vault} do
      {:ok, m1} = Notes.create_folder_marker(user, vault, "Trash")
      assert {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "Trash")
      refute is_nil(Engram.Fixtures.raw_note!(m1.id).deleted_at)

      {:ok, m2} = Notes.create_folder_marker(user, vault, "Trash")
      assert m2.id == m1.id
      assert is_nil(m2.deleted_at)
    end
  end

  describe "create_folder_marker/3" do
    test "makes a live, listed folder row with an encrypted name", %{user: user, vault: vault} do
      assert {:ok, %{id: id, folder: "Projects/Active"}} =
               Notes.create_folder_marker(user, vault, "Projects/Active")

      assert Engram.Fixtures.explicit_folders(user, vault) == ["Projects/Active"]

      row = Engram.Repo.get!(Engram.Folders.Folder, id, skip_tenant_check: true)
      assert row.explicit
      assert is_nil(row.deleted_at)
      {:ok, dek} = Engram.Crypto.get_dek(user)

      assert {:ok, "Active"} =
               Engram.Folders.Rows.decrypt_name(
                 dek,
                 id,
                 row.dek_version,
                 row.name_ciphertext,
                 row.name_nonce
               )
    end

    test "is idempotent — second call returns the existing row", %{user: user, vault: vault} do
      {:ok, a} = Notes.create_folder_marker(user, vault, "Projects")
      {:ok, b} = Notes.create_folder_marker(user, vault, "Projects")
      assert a.id == b.id
    end

    test "rejects root path", %{user: user, vault: vault} do
      assert {:error, :root_folder_not_marker} = Notes.create_folder_marker(user, vault, "")
    end

    test "brings a deleted folder back on re-create", %{user: user, vault: vault} do
      {:ok, m1} = Notes.create_folder_marker(user, vault, "Trash")
      {:ok, _} = Notes.delete_folder_marker(user, vault, "Trash")

      {:ok, m2} = Notes.create_folder_marker(user, vault, "Trash")
      assert m2.id == m1.id
      assert Engram.Fixtures.explicit_folders(user, vault) == ["Trash"]
    end
  end

  describe "delete_folder_marker/3" do
    test "an existing folder is no longer listed", %{user: user, vault: vault} do
      {:ok, _} = Notes.create_folder_marker(user, vault, "Doomed")
      assert Engram.Fixtures.explicit_folders(user, vault) == ["Doomed"]
      assert {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "Doomed")
      assert Engram.Fixtures.explicit_folders(user, vault) == []
    end

    test "returns :not_found when no marker exists (idempotent caller-side)",
         %{user: user, vault: vault} do
      assert {:ok, :not_found} = Notes.delete_folder_marker(user, vault, "Ghost")
    end

    test "does not touch real notes under the same folder path",
         %{user: user, vault: vault} do
      {:ok, _note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Real/note.md",
            "content" => "body",
            "mtime" => 1.0
          },
          actor: "api"
        )

      {:ok, _marker} = Notes.create_folder_marker(user, vault, "Real")
      {:ok, :deleted} = Notes.delete_folder_marker(user, vault, "Real")

      {:ok, notes} = Notes.list_notes_in_folder(user, vault, "Real")
      assert length(notes) == 1
    end
  end
end
