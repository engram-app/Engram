defmodule Engram.Notes.V1TombstoneTest do
  # A legacy row (`dek_version` 1, ciphertext with no AAD) whose delete writes
  # path columns must stay one format: the row is decrypted as a whole.
  use Engram.DataCase, async: false

  alias Engram.{Crypto, Fixtures, Folders, KeylessNotes, Notes, Vaults}

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "V1", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp v1_note!(u, v) do
    note = Fixtures.insert_note!(u, v, %{path: "A/n.md", content: "body"})
    assert Fixtures.raw_note!(note.id).dek_version == 1
    note
  end

  defp keyless_v1_note!(u, v) do
    :ok = KeylessNotes.install_shape!()
    note = v1_note!(u, v)
    :ok = Fixtures.name_notes!(u, v)
    :ok = KeylessNotes.keyless!(note.id)
    note
  end

  defp assert_tombstone_reads(u, note, path) do
    row = Fixtures.raw_note!(note.id)
    assert row.deleted_at
    assert {:ok, %{path: ^path, content: "body"}} = Crypto.maybe_decrypt_note_fields(row, u)
  end

  defp assert_restores(u, v, op, path) do
    assert {:ok, %{notes: 1, skipped: []}} = Folders.restore_op(u, v, op)
    assert {:ok, %{content: "body"}} = Notes.get_note(u, v, path)
  end

  test "a delete of a note with no stored path", %{user: u, vault: v} do
    note = keyless_v1_note!(u, v)
    op = Ecto.UUID.generate()
    :ok = Notes.delete_note(u, v, "A/n.md", op_id: op)

    assert_tombstone_reads(u, note, "A/n.md")
    assert_restores(u, v, op, "A/n.md")
  end

  test "a folder delete over a note with no stored path", %{user: u, vault: v} do
    note = keyless_v1_note!(u, v)
    op = Ecto.UUID.generate()
    {:ok, %{notes: 1}} = Folders.delete(u, v, "A", recursive: true, op_id: op)

    assert_tombstone_reads(u, note, "A/n.md")
    assert_restores(u, v, op, "A/n.md")
  end

  test "a delete under a folder moved with no note rewrite", %{user: u, vault: v} do
    note = v1_note!(u, v)
    :ok = Fixtures.name_notes!(u, v)
    {:ok, _} = Folders.rename(u, v, "A", "B")
    assert Fixtures.raw_note!(note.id).dek_version == 1
    op = Ecto.UUID.generate()
    :ok = Notes.delete_note(u, v, "B/n.md", op_id: op)

    assert_tombstone_reads(u, note, "B/n.md")
    assert_restores(u, v, op, "B/n.md")
  end

  test "rebinding a legacy note with no stored path", %{user: u, vault: v} do
    note = keyless_v1_note!(u, v)
    {:ok, dek} = Crypto.get_dek(u)

    assert :ok =
             Engram.Repo.with_tenant!(u.id, fn ->
               Engram.Crypto.AadRebind.rebind_note(Fixtures.raw_note!(note.id), dek)
             end)

    assert Fixtures.raw_note!(note.id).dek_version == 2
    assert {:ok, %{content: "body"}} = Notes.get_note(u, v, "A/n.md")
  end

  defp legacy_marker!(u, v, folder) do
    {:ok, marker} = Notes.create_folder_marker(u, v, folder)
    {:ok, dek} = Crypto.get_dek(u)
    {ct, nonce} = Crypto.Envelope.encrypt(folder, dek, <<>>)

    Engram.Repo.query!(
      "UPDATE notes SET folder_ciphertext = $2, folder_nonce = $3, dek_version = 1 WHERE id = $1",
      [Ecto.UUID.dump!(marker.id), ct, nonce]
    )

    marker
  end

  # Both renames: the cascade, and the one that moves the folder row only.
  for {name, rename} <- [cascade: &Notes.rename_folder/4, folder_row: &Engram.Folders.rename/4] do
    test "a rename of a legacy folder marker (#{name})", %{user: u, vault: v} = ctx do
      :ok = Fixtures.marker_rows(ctx)
      marker = legacy_marker!(u, v, "M")

      {:ok, _} = unquote(rename).(u, v, "M", "N")

      # A marker stores only its folder name, sealed in the row's own format.
      row = Fixtures.raw_note!(marker.id)
      aad = Crypto.row_aad(:notes, :folder, row.id, row.dek_version)
      {:ok, dek} = Crypto.get_dek(u)

      assert {:ok, "N"} =
               Crypto.Envelope.decrypt(row.folder_ciphertext, row.folder_nonce, dek, aad)

      assert ["N"] = u |> Notes.list_folder_markers(v) |> Enum.map(& &1.folder)
    end
  end
end
