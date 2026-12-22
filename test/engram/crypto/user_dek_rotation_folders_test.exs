defmodule Engram.Crypto.UserDekRotationFoldersTest do
  # A DEK rotation re-keys `folders` like every other encrypted table: the
  # name envelope and `name_hmac` (the chain walk's key). Without it the
  # `notes_set_folder_ref` trigger, firing when the notes sweep rewrites
  # `folder_hmac`, resolves no folder row and NULLs `folder_ref_id`.
  use Engram.DataCase, async: false

  alias Engram.Crypto
  alias Engram.Crypto.{Envelope, UserDekRotation}
  alias Engram.DataMigrations.FolderTable
  alias Engram.Folders.Folder
  alias Engram.Notes
  alias Engram.Repo

  # Old shape until #3198 (the resumable rotation rework) moves this suite to prod's.
  setup {Engram.Fixtures, :mid_upgrade_shape}

  setup do
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/scroll", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{"result" => %{"points" => [], "next_page_offset" => nil}})
      )
    end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "FolderRotation", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp write!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "# T\n\nbody"}, actor: "api")

    note
  end

  defp folders(user_id) do
    Repo.all(from(f in Folder, where: f.user_id == ^user_id, order_by: f.id),
      skip_tenant_check: true
    )
  end

  defp ref_id(note_id),
    do:
      Repo.query!("SELECT folder_ref_id FROM notes WHERE id = $1", [Ecto.UUID.dump!(note_id)]).rows
      |> hd()
      |> hd()

  test "rotation re-keys folder names and hmacs, and notes keep resolving their folder", %{
    user: user,
    vault: vault
  } do
    note = write!(user, vault, "Projects/Alpha/one.md")
    deep = write!(user, vault, "Projects/Alpha/Beta/Gamma/Delta/two.md")
    root_note = write!(user, vault, "top.md")
    trashed = write!(user, vault, "Old/Gone/three.md")
    FolderTable.run_pass(user_ids: [user.id])

    # A soft-deleted folder with a trashed note in it. The note goes first,
    # as a recursive delete orders it: a live note under a dying folder row
    # is refused (`notes_live_folder_ref_check`).
    Repo.query!("UPDATE notes SET deleted_at = now() WHERE id = $1", [Ecto.UUID.dump!(trashed.id)])

    Repo.query!(
      "UPDATE folders SET deleted_at = now() WHERE id = (SELECT folder_ref_id FROM notes WHERE id = $1)",
      [Ecto.UUID.dump!(trashed.id)]
    )

    before = folders(user.id)
    # Six folders and the root row (S6 step 1b, `Rows.root_id/1`).
    assert length(before) == 7 + 1
    deep_before = ref_id(deep.id)
    ref_before = ref_id(note.id)
    assert ref_before
    # S6 step 1b: a root note names the vault's root row.
    root_ref = Ecto.UUID.dump!(vault.id)
    assert ref_id(root_note.id) == root_ref

    assert :ok = UserDekRotation.rotate_user(user.id)

    user = Engram.Accounts.get_user_uncached(user.id)
    {:ok, dek} = Crypto.get_dek(user)
    {:ok, fk} = Crypto.dek_filter_key(user)
    after_rows = folders(user.id)

    assert Enum.map(after_rows, & &1.id) == Enum.map(before, & &1.id)

    by_name =
      Map.new(after_rows, fn f ->
        {:ok, name} =
          Envelope.decrypt(
            f.name_ciphertext,
            f.name_nonce,
            dek,
            Crypto.aad_for_row(:folders, :name, f.id)
          )

        assert f.name_hmac == Folder.name_hmac(fk, name)
        {name, f}
      end)

    # Every live folder is found by its chain under the NEW key (S6 step 3:
    # there is no path hash to re-key).
    walked =
      Repo.with_tenant!(user.id, fn ->
        Engram.Folders.Rows.ids_by_path(user, vault.id, [
          "Projects",
          "Projects/Alpha",
          "Projects/Alpha/Beta/Gamma"
        ])
      end)

    assert walked == %{
             "Projects" => by_name["Projects"].id,
             "Projects/Alpha" => by_name["Alpha"].id,
             "Projects/Alpha/Beta/Gamma" => by_name["Gamma"].id
           }

    assert by_name["Gone"].deleted_at

    # The trigger found the re-keyed row: same folder, no orphan, no duplicate.
    assert ref_id(note.id) == Ecto.UUID.dump!(by_name["Alpha"].id)
    assert ref_id(deep.id) == deep_before
    assert ref_id(root_note.id) == root_ref
    # The root row's empty name is re-keyed like any other (decrypted above).
    assert by_name[""].id == vault.id

    # A trashed note in a soft-deleted folder keeps naming that row through
    # the rotation (row ids do not change; a tombstone's ref is not released).
    assert ref_id(trashed.id) == Ecto.UUID.dump!(by_name["Gone"].id)

    Repo.query!("UPDATE folders SET deleted_at = NULL WHERE id = $1", [
      Ecto.UUID.dump!(by_name["Gone"].id)
    ])

    Repo.query!("UPDATE notes SET deleted_at = NULL WHERE id = $1", [Ecto.UUID.dump!(trashed.id)])
    FolderTable.run_pass(user_ids: [user.id])
    assert ref_id(trashed.id) == Ecto.UUID.dump!(by_name["Gone"].id)

    # A second pass over the data migration has nothing to do (no duplicate tree).
    assert :done = FolderTable.run_pass(user_ids: [user.id])
    assert length(folders(user.id)) == 7 + 1
  end

  # #2413: the rotation re-encrypts every attachment path (a fresh nonce) and
  # keeps its folder, so a current reference's stamp moves with the nonce; a
  # reference that was not current stays not current, for the drain.
  test "a rotation carries a current attachment reference's stamp to the new nonce", %{
    user: user,
    vault: vault
  } do
    put = fn path ->
      {:ok, att} =
        Engram.Attachments.upsert_attachment(user, vault, %{
          "path" => path,
          "content_base64" => Base.encode64("bytes of " <> path)
        })

      att
    end

    current = put.("Pics/a.png")
    stale = put.("Pics/b.png")

    Repo.query!("UPDATE attachments SET folder_ref_stamp = NULL WHERE id = $1", [
      Ecto.UUID.dump!(stale.id)
    ])

    stamp = fn id ->
      %{rows: [[nonce, matches]]} =
        Repo.query!(
          "SELECT path_nonce, folder_ref_stamp IS NOT DISTINCT FROM path_nonce FROM attachments WHERE id = $1",
          [Ecto.UUID.dump!(id)]
        )

      {nonce, matches}
    end

    {nonce_before, true} = stamp.(current.id)
    assert :ok = UserDekRotation.rotate_user(user.id)

    {nonce_after, matches} = stamp.(current.id)
    assert nonce_after != nonce_before
    assert matches
    assert {_, false} = stamp.(stale.id)
  end

  test "a looping parent chain does not hang or fail the rotation", %{user: user, vault: vault} do
    write!(user, vault, "P/Q/n.md")
    FolderTable.run_pass(user_ids: [user.id])
    [a, b] = folders(user.id)

    Repo.query!("UPDATE folders SET parent_id = $2 WHERE id = $1", [
      Ecto.UUID.dump!(a.id),
      Ecto.UUID.dump!(b.id)
    ])

    Repo.query!("UPDATE folders SET parent_id = $2 WHERE id = $1", [
      Ecto.UUID.dump!(b.id),
      Ecto.UUID.dump!(a.id)
    ])

    assert :ok = UserDekRotation.rotate_user(user.id)
  end
end
