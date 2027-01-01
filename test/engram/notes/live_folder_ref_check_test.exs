defmodule Engram.Notes.LiveFolderRefCheckTest do
  # Release Q3, SQL rework step 9 expand: `notes_live_folder_ref_check`, every
  # LIVE note row names a folder row (`folder_ref_id`), the root included
  # (the root row, id = vault id, `Engram.Folders.Rows.root_id/1`).
  # Tombstones and folder markers keep a NULL reference by design
  # Each writer test drives a fresh vault
  # and reads the raw column; the check tests are red before the migration.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Folders
  alias Engram.MCP.Handlers
  alias Engram.Notes
  alias Engram.Release.Floor
  alias Engram.Repo
  alias Engram.Vaults.Vault
  alias Engram.Vaults.WelcomeNote

  setup do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Q3", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp note!(user, vault, path, content \\ "# T\n\nbody") do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  defp ref(id) do
    %{rows: [[ref]]} =
      Repo.query!("SELECT folder_ref_id FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)])

    ref && Ecto.UUID.load!(ref)
  end

  defp id_at(user, vault, path) do
    {:ok, note} = Notes.get_note(user, vault, path)
    note.id
  end

  # A root note names the root row; a folder note names some live folder row.
  defp assert_placed(id, vault, :root), do: assert(ref(id) == vault.id)

  defp assert_placed(id, vault, :folder) do
    r = ref(id)
    assert r != nil
    refute r == vault.id
  end

  # The constraint is safe only while no rollback target writes a NULL root
  # reference: root writes are on from release D (0.90.0).
  test "the rollback floor writes root references" do
    assert Floor.at_least?("release-v0.90.0")
  end

  describe "live-note writers set folder_ref_id" do
    test "create, at the root and in a folder", %{user: u, vault: v} do
      assert_placed(note!(u, v, "Root.md").id, v, :root)
      assert_placed(note!(u, v, "A/B/Deep.md").id, v, :folder)
    end

    test "upsert by path keeps it", %{user: u, vault: v} do
      root = note!(u, v, "Root.md")
      deep = note!(u, v, "A/Deep.md")
      note!(u, v, "Root.md", "# T\n\nchanged")
      note!(u, v, "A/Deep.md", "# T\n\nchanged")
      assert_placed(root.id, v, :root)
      assert_placed(deep.id, v, :folder)
    end

    test "rename and move, into and out of the root", %{user: u, vault: v} do
      note = note!(u, v, "A/Old.md")
      {:ok, _} = Notes.rename_note(u, v, "A/Old.md", "A/New.md")
      assert_placed(note.id, v, :folder)
      {:ok, _} = Notes.rename_note(u, v, "A/New.md", "Top.md")
      assert_placed(note.id, v, :root)
      {:ok, _} = Notes.rename_note(u, v, "Top.md", "B/C/Back.md")
      assert_placed(note.id, v, :folder)
    end

    test "CRDT create and relocation, at the root", %{user: u, vault: v} do
      id = Ecto.UUID.generate()
      {:ok, _} = Notes.genesis_crdt_note(u, v, id, "crdt.md")
      assert_placed(id, v, :root)
      {:ok, _} = Notes.genesis_crdt_note(u, v, id, "Dst/crdt.md")
      assert_placed(id, v, :folder)
      {:ok, _} = Notes.genesis_crdt_note(u, v, id, "crdt2.md")
      assert_placed(id, v, :root)
    end

    test "batch move, to the root and to a folder", %{user: u, vault: v} do
      a = note!(u, v, "A/a.md")
      b = note!(u, v, "b.md")
      {:ok, %{moved: 1}} = Notes.batch_move_notes(u, v, [a.id], "root")
      assert_placed(a.id, v, :root)
      {:ok, %{moved: 1}} = Notes.batch_move_notes(u, v, [b.id], {:path, "X/Y"})
      assert_placed(b.id, v, :folder)
    end

    test "folder rename and folder batch move", %{user: u, vault: v} do
      a = note!(u, v, "Old/a.md")
      b = note!(u, v, "Old/Sub/b.md")
      {:ok, _} = Folders.rename(u, v, "Old", "New")
      assert_placed(a.id, v, :folder)
      assert_placed(b.id, v, :folder)

      {:ok, marker} = Notes.create_folder_marker(u, v, "New")
      {:ok, _} = Folders.batch_move(u, v, [marker.id], {:path, "Deep/Er"})
      assert_placed(a.id, v, :folder)
      assert_placed(b.id, v, :folder)
    end

    test "restore from the trash, at the root and in a folder", %{user: u, vault: v} do
      root = note!(u, v, "r.md")
      deep = note!(u, v, "Trash/r.md")
      op = Ecto.UUID.generate()
      :deleted = Notes.delete_note_reporting(u, v, "r.md", op_id: op)
      :deleted = Notes.delete_note_reporting(u, v, "Trash/r.md", op_id: op)
      {:ok, %{notes: 2}} = Folders.restore_op(u, v, op)
      assert_placed(root.id, v, :root)
      assert_placed(deep.id, v, :folder)
    end

    test "restore places a tombstone that holds no reference", %{user: u, vault: v} do
      note = note!(u, v, "r.md")
      op = Ecto.UUID.generate()
      :deleted = Notes.delete_note_reporting(u, v, "r.md", op_id: op)

      %{num_rows: 1} =
        Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [
          Ecto.UUID.dump!(note.id)
        ])

      {:ok, %{notes: 1}} = Folders.restore_op(u, v, op)
      assert_placed(note.id, v, :root)
    end

    # One root row per vault, named "" and under no folder.
    test "root notes share one root row", %{user: u, vault: v} do
      note!(u, v, "a.md")
      note!(u, v, "b.md")

      assert %{rows: [[1]]} =
               Repo.query!("SELECT count(*)::int FROM folders WHERE vault_id = $1", [
                 Ecto.UUID.dump!(v.id)
               ])

      %{rows: [[ct, nonce, parent]]} =
        Repo.query!(
          "SELECT name_ciphertext, name_nonce, parent_id FROM folders WHERE id = $1",
          [Ecto.UUID.dump!(v.id)]
        )

      {:ok, dek} = Crypto.get_dek(u)
      aad = Crypto.row_version_aad_bound()
      assert parent == nil
      assert Engram.Folders.Rows.decrypt_name(dek, v.id, aad, ct, nonce) == {:ok, ""}
    end

    test "a recursive folder delete and its restore", %{user: u, vault: v} do
      a = note!(u, v, "Gone/a.md")
      op = Ecto.UUID.generate()
      {:ok, _} = Folders.delete(u, v, "Gone", recursive: true, op_id: op)
      {:ok, _} = Folders.restore_op(u, v, op)
      assert_placed(a.id, v, :folder)
    end

    test "a write over a tombstone revives it placed", %{user: u, vault: v} do
      note!(u, v, "again.md")
      :ok = Notes.delete_note(u, v, "again.md")
      revived = note!(u, v, "again.md", "# T\n\nback")
      assert_placed(revived.id, v, :root)
    end

    test "the welcome seed", %{user: u, vault: v} do
      :ok = WelcomeNote.seed(u, v)
      assert_placed(id_at(u, v, WelcomeNote.path()), v, :root)
    end

    test "MCP create_note and write_note", %{user: u, vault: v} do
      {:ok, _, _} = Handlers.handle("write_note", u, v, %{"path" => "mcp.md", "content" => "x"})
      {:ok, _, _} = Handlers.handle("write_note", u, v, %{"path" => "M/mcp.md", "content" => "x"})

      {:ok, _, _} =
        Handlers.handle("create_note", u, v, %{
          "title" => "Made",
          "content" => "x",
          # The root, as `before_txn/4` places it (skips the embed lookup).
          :placed_folder => ""
        })

      assert_placed(id_at(u, v, "mcp.md"), v, :root)
      assert_placed(id_at(u, v, "M/mcp.md"), v, :folder)
      assert_placed(id_at(u, v, "Made.md"), v, :root)
    end

    test "deleting the vault row cascades without tripping the check", %{user: u, vault: v} do
      note!(u, v, "root.md")
      note!(u, v, "A/B/deep.md")
      {1, _} = Repo.delete_all(from(x in Vault, where: x.id == ^v.id), skip_tenant_check: true)
    end
  end

  # A live note with no stored path has only its folder row and name, so its
  # shape CHECK refuses the NULL first. A row written before release P's drop
  # still stores its path, and only this check covers it.
  @kinds [
    {"no stored path", :keyless, "notes_kind_shape_v5_check"},
    {"a stored path", :keyed, "notes_live_folder_ref_check"}
  ]

  defp note_of!(:keyless, user, vault, path), do: note!(user, vault, path)

  defp note_of!(:keyed, user, vault, path) do
    :ok = Engram.Fixtures.keyed_writes!()
    note = note!(user, vault, path)
    assert is_binary(Engram.Fixtures.raw_note!(note.id).path_hmac)
    note
  end

  describe "notes_live_folder_ref_check" do
    for {what, kind, constraint} <- @kinds do
      test "a live note with a NULL reference is refused, #{what}", %{user: u, vault: v} do
        note = note_of!(unquote(kind), u, v, "A/live.md")

        error =
          assert_raise Postgrex.Error, fn ->
            Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [
              Ecto.UUID.dump!(note.id)
            ])
          end

        assert error.postgres.code == :check_violation
        assert error.postgres.constraint == unquote(constraint)
      end
    end

    test "a live root note with a NULL reference is refused", %{user: u, vault: v} do
      note = note!(u, v, "live.md")

      error =
        assert_raise Postgrex.Error, fn ->
          Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [
            Ecto.UUID.dump!(note.id)
          ])
        end

      assert error.postgres.code == :check_violation
    end

    # `folders_release_refs` (20261106100200) NULLs the live notes a dying
    # folder row still holds. Under the check that is refused: the folder
    # write fails, nothing changes, and the note keeps its reference (the
    # drift row the drain used to heal is never written).
    for {what, kind, constraint} <- @kinds do
      test "a folder row dying under a live note, #{what}", %{user: u, vault: v} do
        note = note_of!(unquote(kind), u, v, "D/n.md")
        row = ref(note.id)

        assert {:error, %Postgrex.Error{postgres: pg}} =
                 Repo.transaction(fn ->
                   case Repo.query("UPDATE folders SET deleted_at = now() WHERE id = $1", [
                          Ecto.UUID.dump!(row)
                        ]) do
                     {:error, error} -> Repo.rollback(error)
                     {:ok, _} -> :ok
                   end
                 end)

        assert pg.code == :check_violation
        assert pg.constraint == unquote(constraint)
        assert ref(note.id) == row
        assert Engram.FolderRows.row(row).deleted_at == nil
      end
    end

    test "a tombstone and a folder marker may hold NULL", %{user: u, vault: v} = ctx do
      :ok = Engram.Fixtures.marker_rows(ctx)
      note = note!(u, v, "A/dead.md")
      :ok = Notes.delete_note(u, v, "A/dead.md")
      {:ok, marker} = Notes.create_folder_marker(u, v, "Marked")

      %{num_rows: 2} =
        Repo.query!(
          "UPDATE notes SET folder_ref_id = NULL WHERE id = ANY($1) " <>
            "AND (deleted_at IS NOT NULL OR kind = 'folder')",
          [[Ecto.UUID.dump!(note.id), Ecto.UUID.dump!(marker.id)]]
        )
    end
  end
end
