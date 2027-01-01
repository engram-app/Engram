defmodule Engram.Notes.FolderCopyTest do
  @moduledoc """
  Engram#3052: with `:folder_copy_write_stop` on, no note write stores its
  own copy of the folder (`folder_ciphertext`, `folder_nonce`): the folder is
  the `folders` row the note points at. Every writer is driven here, then
  every kind of read on what it wrote. Off (the default), rows are written
  exactly as before.
  """
  use Engram.DataCase, async: false

  alias Engram.Bookkeeping.Canary
  alias Engram.{Crypto, Folders, Notes, Repo, ServiceConfig}
  alias Engram.Crypto.{Envelope, UserDekRotation}
  alias Engram.Notes.{CrdtBridge, CrdtCheckpoint, CrdtRegistry, FolderCopy}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "FolderCopy", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp stop!(value), do: ServiceConfig.put_override(:folder_copy_write_stop, value)

  defp save!(u, v, path, content \\ "# T\n\nbody") do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => content}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
    CrdtRegistry.terminate_room(n.id)
    n
  end

  defp raw(u, id), do: Repo.with_tenant!(u.id, fn -> Engram.Fixtures.raw_note!(id) end)

  defp copy(u, id) do
    row = raw(u, id)
    {row.folder_ciphertext, row.folder_nonce, row.folder_hmac}
  end

  # The folder the stored copy says, nil when the row stores none.
  defp copied_folder(u, id) do
    case raw(u, id) do
      %{folder_ciphertext: nil, folder_nonce: nil} ->
        nil

      row ->
        aad = Crypto.row_aad(:notes, :folder, row.id, row.dek_version)
        dek = Crypto.dek!(Repo.reload!(u))
        {:ok, folder} = Envelope.decrypt(row.folder_ciphertext, row.folder_nonce, dek, aad)
        folder
    end
  end

  # What a client is shown of a live note, by path, id, feed and listing.
  defp assert_shown(u, v, id, path) do
    folder = Notes.Helpers.extract_folder(path)
    assert {:ok, %{id: ^id, path: ^path, folder: ^folder}} = Notes.get_note(u, v, path)
    assert {:ok, %{path: ^path, folder: ^folder}} = Notes.get_note_by_id(u, v, id)
    {:ok, in_folder} = Notes.list_notes_in_folder(u, v, folder)
    assert id in Enum.map(in_folder, & &1.id)
    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(u, v, 0)
    assert %{path: ^path} = Enum.find(changes, &(&1.id == id))
    assert Canary.run().drift.folder_ref == 0
  end

  describe "the switch" do
    test "off by default: every write stores the copy", %{user: u, vault: v} do
      refute FolderCopy.stop?()
      n = save!(u, v, "A/B/n.md")
      assert copied_folder(u, n.id) == "A/B"

      before = copy(u, n.id)
      save!(u, v, "A/B/n.md", "# T\n\nedited")
      assert copy(u, n.id) == before

      {:ok, _} = Notes.rename_note(u, v, "A/B/n.md", "C/n.md", actor: "api")
      assert copied_folder(u, n.id) == "C"
      assert_shown(u, v, n.id, "C/n.md")
    end

    test "turned off again, a note saved without a copy gets one at its next save",
         %{user: u, vault: v} do
      stop!(true)
      n = save!(u, v, "A/n.md")
      assert copied_folder(u, n.id) == nil

      stop!(false)
      assert_shown(u, v, n.id, "A/n.md")
      save!(u, v, "A/n.md", "# T\n\nedited")
      assert copied_folder(u, n.id) == "A"
      assert_shown(u, v, n.id, "A/n.md")
    end
  end

  describe "on" do
    setup do
      stop!(true)
      :ok
    end

    test "create, in a folder and at the root", %{user: u, vault: v} do
      n = save!(u, v, "A/B/n.md")
      r = save!(u, v, "r.md")
      assert copy(u, n.id) == {nil, nil, nil}
      assert copy(u, r.id) == {nil, nil, nil}
      assert_shown(u, v, n.id, "A/B/n.md")
      assert_shown(u, v, r.id, "r.md")
      assert {:ok, folders} = Notes.list_folders_implied_by_notes(u, v)
      assert "A/B" in folders
    end

    test "an edit keeps the location it has: no name is sealed again", %{user: u, vault: v} do
      n = save!(u, v, "A/n.md")
      before = raw(u, n.id)
      save!(u, v, "A/n.md", "# T\n\nedited")
      now = raw(u, n.id)

      assert copy(u, n.id) == {nil, nil, nil}
      assert now.name_nonce == before.name_nonce
      assert {:ok, %{content: "# T\n\nedited"}} = Notes.get_note(u, v, "A/n.md")
      assert_shown(u, v, n.id, "A/n.md")
    end

    test "an edit in the editor (a checkpoint)", %{user: u, vault: v} do
      n = save!(u, v, "A/n.md")
      {:ok, state} = Crypto.decrypt_crdt_state(raw(u, n.id), u)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "typed\n")
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, n.id, doc)

      assert copy(u, n.id) == {nil, nil, nil}
      assert {:ok, %{content: "typed\n"}} = Notes.get_note(u, v, "A/n.md")
      assert_shown(u, v, n.id, "A/n.md")
    end

    test "a note saved before the stop keeps its copy until it moves", %{user: u, vault: v} do
      stop!(false)
      n = save!(u, v, "A/n.md")
      before = copy(u, n.id)
      stop!(true)

      save!(u, v, "A/n.md", "# T\n\nedited")
      assert copy(u, n.id) == before

      {:ok, _} = Notes.rename_note(u, v, "A/n.md", "B/m.md", actor: "api")
      assert copy(u, n.id) == {nil, nil, nil}
      assert_shown(u, v, n.id, "B/m.md")
    end

    test "a folder rename, and a merge into a live folder", %{user: u, vault: v} do
      n = save!(u, v, "Old/Sub/n.md")
      {:ok, _} = Folders.rename(u, v, "Old", "New")
      assert_shown(u, v, n.id, "New/Sub/n.md")

      # A folder whose only note was deleted keeps its row: a rename onto it
      # merges, which writes every note under the source.
      stop!(false)
      old = save!(u, v, "New/old.md")
      stop!(true)
      t = save!(u, v, "Target/t.md")
      :ok = Notes.delete_note(u, v, "Target/t.md", actor: "api")
      assert copy(u, t.id) == {nil, nil, nil}
      {:ok, _} = Folders.rename(u, v, "New", "Target")
      assert copy(u, old.id) == {nil, nil, nil}
      assert_shown(u, v, old.id, "Target/old.md")
      assert copy(u, n.id) == {nil, nil, nil}
      assert_shown(u, v, n.id, "Target/Sub/n.md")
      save!(u, v, "Target/Sub/n.md", "# T\n\nafter")
      assert_shown(u, v, n.id, "Target/Sub/n.md")
    end

    test "delete and restore a folder, under a renamed parent too", %{user: u, vault: v} do
      n = save!(u, v, "Docs/In/n.md")
      {:ok, _} = Folders.rename(u, v, "Docs", "Papers")
      op = Ecto.UUID.generate()
      assert {:ok, %{notes: 1}} = Folders.delete(u, v, "Papers", recursive: true, op_id: op)
      assert copy(u, n.id) == {nil, nil, nil}
      assert {:error, :not_found} = Notes.get_note(u, v, "Papers/In/n.md")

      assert {:ok, %{notes: 1}} = Folders.restore_op(u, v, op)
      assert copy(u, n.id) == {nil, nil, nil}
      assert_shown(u, v, n.id, "Papers/In/n.md")
    end

    # What makes a missing copy safe: the drift readers and the FolderTable heal
    # place a note with NO reference by its copy, and no such live note can be
    # written: `notes_live_folder_ref_check` refuses it (and, for a note with no
    # stored path, the shape check does too).
    test "a note without a copy cannot lose its folder reference", %{user: u, vault: v} do
      n = save!(u, v, "A/n.md")

      for sql <- [
            "UPDATE notes SET folder_ref_id = NULL WHERE id = $1",
            "UPDATE folders SET deleted_at = now() " <>
              "WHERE id = (SELECT folder_ref_id FROM notes WHERE id = $1)"
          ] do
        assert_raise Postgrex.Error, ~r/notes_(live_folder_ref|kind_shape_v5)_check/, fn ->
          Repo.transaction(fn -> Repo.query!(sql, [Ecto.UUID.dump!(n.id)]) end, mode: :savepoint)
        end
      end

      assert_shown(u, v, n.id, "A/n.md")
    end

    test "a folder marker keeps its own name", %{user: u, vault: v} do
      {:ok, _} = Notes.create_folder_marker(u, v, "Empty")
      save!(u, v, "A/n.md")
      assert {:ok, folders} = Notes.list_folders(u, v)
      assert "Empty" in folders
    end

    test "key rotation: live and trashed notes, with and without a copy",
         %{user: u, vault: v} do
      stop!(false)
      old = save!(u, v, "A/old.md")
      stop!(true)
      new = save!(u, v, "A/new.md")
      gone = save!(u, v, "T/gone.md")
      op = Ecto.UUID.generate()
      {:ok, %{notes: 1}} = Folders.delete(u, v, "T", recursive: true, op_id: op)

      assert :ok = UserDekRotation.rotate_user(u.id)
      u = Repo.reload!(u)
      assert u.dek_version == 2

      assert copied_folder(u, old.id) == "A"
      assert copy(u, new.id) == {nil, nil, nil}
      assert_shown(u, v, old.id, "A/old.md")
      assert_shown(u, v, new.id, "A/new.md")
      assert {:ok, %{notes: 1}} = Folders.restore_op(u, v, op)
      assert_shown(u, v, gone.id, "T/gone.md")
    end

    # The copy was what the canary compared a live folder row's path with. With
    # none it still reports a note whose folder row is gone.
    test "the canary reports a note whose folder row is deleted", %{user: u, vault: v} do
      n = save!(u, v, "A/n.md")
      assert Canary.run().drift.folder_ref == 0

      Repo.query!("SET LOCAL session_replication_role = replica")

      Repo.query!(
        "UPDATE folders SET deleted_at = now() " <>
          "WHERE id = (SELECT folder_ref_id FROM notes WHERE id = $1)",
        [Ecto.UUID.dump!(n.id)]
      )

      Repo.query!("SET LOCAL session_replication_role = origin")
      assert Canary.run().drift.folder_ref == 1
    end
  end
end
