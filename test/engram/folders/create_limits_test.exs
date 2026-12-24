defmodule Engram.Folders.CreateLimitsTest do
  # One import left 56k empty folders in a free vault (prod, 2026-12-23), most
  # from dependency trees. A create refuses folders only tools make, and new
  # ones past the plan's cap; whatever a vault already holds stays.
  use Engram.DataCase, async: true
  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Billing, Folders, Notes, Repo}
  alias Engram.Folders.{Folder, Rows, ToolFolders}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp cap(user, n) do
    insert(:user_limit_override, user: user, key: "folders_cap", value: %{"v" => n})
    Billing.OverrideCache.evict(user.id)
  end

  defp explicit(user, vault), do: Enum.sort(Engram.Fixtures.explicit_folders(user, vault))

  defp note(user, vault, path) do
    attrs = %{"path" => path, "content" => "hi", "mtime" => 1.0}
    Notes.upsert_note(user, vault, attrs, actor: "api")
  end

  defp live(user, vault) do
    {:ok, dek} = Engram.Crypto.get_dek(user)

    Repo.with_tenant!(user.id, fn ->
      ids =
        from(f in Folder,
          where: f.vault_id == ^vault.id and is_nil(f.deleted_at) and f.id != ^vault.id,
          select: f.id
        )
        |> Repo.all()

      dek |> Rows.paths_by_ids(vault.id, ids) |> Map.values() |> Enum.sort()
    end)
  end

  describe "tool folders" do
    test "are refused at any depth, the rest of the batch is made", %{user: u, vault: v} do
      sent = ["Ideas", "app/node_modules/pkg", "node_modules", "x/__pycache__"]
      assert {:ok, reply} = Folders.create_markers(u, v, sent)
      assert Enum.map(reply.folders, & &1.name) == ["Ideas"]
      assert Enum.sort(reply.rejected) == Enum.sort(sent -- ["Ideas"])
      assert reply.reason == :tool_folder
      assert explicit(u, v) == ["Ideas"]
    end

    test "match whole names only", %{user: u, vault: v} do
      names = ["about node_modules", "node_modules notes/a", "target", "build", "dist"]
      assert {:ok, %{rejected: []}} = Folders.create_markers(u, v, names)
      assert explicit(u, v) == Enum.sort(names)
    end

    test "a call naming only tool folders spends no create budget", %{user: u, vault: v} do
      me = self()

      :telemetry.attach(
        {__MODULE__, me},
        [:engram, :repo, :query],
        fn _, _, _, _ -> if self() == me, do: send(me, :query) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, me}) end)
      assert {:ok, %{folders: []}} = Folders.create_markers(u, v, ["a/node_modules"])
      refute_received :query
    end

    test "a note inside one is still stored", %{user: u, vault: v} do
      assert {:ok, _} =
               Notes.upsert_note(
                 u,
                 v,
                 %{"path" => "node_modules/a.md", "content" => "hi", "mtime" => 1.0},
                 actor: "api"
               )
    end

    # The plugin's list compares the same way: a folder it does not know as a
    # tool's could go to the trash on the user's disk after a cleanup here.
    test "names match in their own case only" do
      assert ToolFolders.in_tool_folder?("a/node_modules/b")
      refute ToolFolders.in_tool_folder?("a/Node_Modules/b")
    end
  end

  describe "the plan's cap" do
    test "a batch fills the room left and names the rest", %{user: u, vault: v} do
      cap(u, 3)
      assert {:ok, %{rejected: []}} = Folders.create_markers(u, v, ["a", "b"])
      assert {:ok, reply} = Folders.create_markers(u, v, ["c", "d", "e"])
      assert Enum.map(reply.folders, & &1.name) == ["c"]
      assert reply.rejected == ["d", "e"]
      assert reply.reason == :folder_limit
      assert explicit(u, v) == ["a", "b", "c"]
    end

    test "a re-create of a folder it has is never refused", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["a", "b"])
      cap(u, 1)
      assert {:ok, reply} = Folders.create_markers(u, v, ["new", "b", "a"])
      assert Enum.map(reply.folders, & &1.name) == ["b", "a"]
      assert reply.rejected == ["new"]
    end

    test "a vault over the cap keeps its folders and takes notes in them", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["a", "b"])
      cap(u, 1)

      assert {:ok, _} = note(u, v, "a/n.md")
      assert {:ok, _} = note(u, v, "root.md")
      assert {:error, {:folders_cap_reached, 1, 1}} = note(u, v, "New/n.md")
      assert {:error, {:folders_cap_reached, 1, 1}} = note(u, v, "a/deeper/n.md")
      assert live(u, v) == ["a", "b"]

      # A refused note leaves no job behind for a note that does not exist.
      assert length(all_enqueued(worker: Engram.Workers.NoteCommitted)) == 2
    end

    test "every folder counts, the ones a note's path makes too", %{user: u, vault: v} do
      cap(u, 3)
      assert {:ok, _} = note(u, v, "a/b/n.md")
      assert {:ok, %{rejected: ["x/y"]}} = Folders.create_markers(u, v, ["x/y"])
      assert {:ok, %{rejected: []}} = Folders.create_markers(u, v, ["x"])
      assert {:error, {:folders_cap_reached, 3, 3}} = note(u, v, "z/n.md")
      assert live(u, v) == ["a", "a/b", "x"]
    end

    test "making a folder that notes hold explicit costs nothing", %{user: u, vault: v} do
      {:ok, _} = note(u, v, "a/n.md")
      cap(u, 1)
      assert {:ok, %{rejected: []}} = Folders.create_markers(u, v, ["a"])
      assert explicit(u, v) == ["a"]
    end

    test "a folder that does not fit does not block a later one that does", %{user: u, vault: v} do
      cap(u, 2)
      assert {:ok, reply} = Folders.create_markers(u, v, ["a/b/c", "d", "d/e"])
      assert Enum.map(reply.folders, & &1.name) == ["d", "d/e"]
      assert reply.rejected == ["a/b/c"]
    end

    test "a move and a rename into a new folder still pass", %{user: u, vault: v} do
      {:ok, _} = note(u, v, "a/n.md")
      cap(u, 1)
      assert {:ok, _} = Notes.rename_note(u, v, "a/n.md", "b/n.md")
      assert "b" in live(u, v)
    end

    test "a file is refused before its bytes are stored", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["a"])
      cap(u, 1)
      file = &%{"path" => &1, "content_base64" => Base.encode64("x"), "mtime" => 1.0}

      assert {:error, {:folders_cap_reached, 1, 1}} =
               Engram.Attachments.upsert_attachment(u, v, file.("new/p.png"))

      assert Map.keys(Engram.Attachments.past_folder_cap(u, v, ["new/p.png", "a/p.png", "p.png"])) ==
               ["new/p.png"]

      assert live(u, v) == ["a"]
    end

    test "a socket create that opts out still makes its folder", %{user: u, vault: v} do
      cap(u, 0)
      make = &Notes.genesis_crdt_note(u, v, Ecto.UUID.generate(), &1, &2)
      assert {:error, {:folders_cap_reached, 0, 0}} = make.("New/a.md", [])
      assert {:ok, _} = make.("New/a.md", folder_cap: false)
      assert live(u, v) == ["New"]
    end

    test "deleting a folder frees a place, and undo is not refused", %{user: u, vault: v} do
      cap(u, 1)
      op = Ecto.UUID.generate()
      {:ok, _} = Folders.create_markers(u, v, ["a"])
      {:ok, _} = Folders.delete(u, v, "a", recursive: true, op_id: op)
      assert {:ok, %{rejected: []}} = Folders.create_markers(u, v, ["b"])

      assert {:ok, %{folders: 1}} = Folders.restore_op(u, v, op)
      assert explicit(u, v) == ["a", "b"]
      assert {:ok, %{rejected: ["c"]}} = Folders.create_markers(u, v, ["c"])
    end

    test "a limit that cannot be read allows no new folder", %{user: u, vault: v} do
      cap(u, "2")
      assert {:ok, %{folders: [], reason: :folder_limit}} = Folders.create_markers(u, v, ["a"])
    end

    test "a negative limit allows no new folder", %{user: u, vault: v} do
      cap(u, -5)
      assert {:ok, %{reason: :folder_limit}} = Folders.create_markers(u, v, ["c"])
      assert {:error, {:folders_cap_reached, 0, 0}} = note(u, v, "c/n.md")
    end

    # Its row stays, but no listing shows it: the user has nothing to delete.
    test "a folder whose last note was deleted or moved out frees its place", ctx do
      %{user: u, vault: v} = ctx
      cap(u, 3)
      {:ok, _} = note(u, v, "a/1.md")
      {:ok, _} = note(u, v, "b/deep/1.md")
      :ok = Notes.delete_note(u, v, "a/1.md")
      {:ok, _} = Notes.rename_note(u, v, "b/deep/1.md", "moved.md")
      assert {:ok, []} = Notes.list_folders(u, v)
      assert live(u, v) == ["a", "b", "b/deep"]

      assert {:ok, %{rejected: []}} = Folders.create_markers(u, v, ["c"])
      assert {:ok, _} = note(u, v, "d/e/1.md")
      assert {:error, {:folders_cap_reached, 3, 3}} = note(u, v, "f/1.md")
      assert {:ok, %{rejected: ["f"]}} = Folders.create_markers(u, v, ["f"])
    end

    test "a folder above a file, or above an explicit one, keeps its place", ctx do
      %{user: u, vault: v} = ctx
      file = %{"path" => "a/b/p.png", "content_base64" => Base.encode64("x"), "mtime" => 1.0}
      {:ok, _} = Engram.Attachments.upsert_attachment(u, v, file)
      {:ok, _} = Folders.create_markers(u, v, ["x/y"])
      {:ok, _} = note(u, v, "gone/1.md")
      :ok = Notes.delete_note(u, v, "gone/1.md")
      cap(u, 4)
      assert {:error, {:folders_cap_reached, 4, 4}} = note(u, v, "z/1.md")
    end

    test "a refused note leaves the vault's seq alone", %{user: u, vault: v} do
      cap(u, 0)
      seq = Engram.Vaults.current_seq(u.id, v.id)
      assert {:error, {:folders_cap_reached, 0, 0}} = note(u, v, "c/1.md")
      make = Notes.genesis_crdt_note(u, v, Ecto.UUID.generate(), "c/2.md", [])
      assert {:error, {:folders_cap_reached, 0, 0}} = make
      assert Engram.Vaults.current_seq(u.id, v.id) == seq
    end

    test "a batch larger than the room left stays inside the limit", %{user: u, vault: v} do
      {:ok, _} = note(u, v, "a/1.md")
      {:ok, _} = note(u, v, "b/1.md")
      cap(u, 3)

      assert {:ok, %{rejected: ["d", "e", "f"]}} =
               Folders.create_markers(u, v, ["c", "d", "e", "f"])
    end

    test "a refused deep note is told what the vault holds", %{user: u, vault: v} do
      {:ok, _} = note(u, v, "a/1.md")
      {:ok, _} = note(u, v, "b/1.md")
      cap(u, 3)
      assert {:error, {:folders_cap_reached, 3, 2}} = note(u, v, "w/x/y/z/1.md")
    end

    test "a refused file is told what the vault holds", %{user: u, vault: v} do
      {:ok, _} = note(u, v, "a/1.md")
      cap(u, 3)

      assert %{"x/y/z/p.png" => {:folders_cap_reached, 3, 1}} =
               Engram.Attachments.past_folder_cap(u, v, ["x/y/z/p.png"])
    end

    test "is checked again under the vault lock", %{user: u, vault: v} do
      cap(u, 1)
      me = self()

      # What a racing create commits before this one gets the lock.
      :telemetry.attach(
        {__MODULE__, :race, me},
        [:engram, :repo, :query],
        fn _, _, %{query: sql}, _ ->
          if self() == me and sql =~ "UPDATE vaults SET change_seq" and
               Process.put(:raced, true) == nil do
            Repo.with_tenant!(u.id, fn ->
              {:ok, ids} = Engram.Folders.Rows.ensure_all(u, v.id, ["racer"])

              Repo.update_all(
                from(f in Engram.Folders.Folder, where: f.id in ^Map.values(ids)),
                set: [explicit: true]
              )
            end)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, :race, me}) end)
      assert {:ok, %{rejected: ["mine"]}} = Folders.create_markers(u, v, ["mine"])
      assert Process.get(:raced)
      assert explicit(u, v) == ["racer"]
    end

    test "each vault has its own count", %{user: u, vault: v} do
      cap(u, 1)
      {:ok, _} = Folders.create_markers(u, v, ["a"])
      other = insert(:vault, user: u)
      assert {:ok, %{rejected: []}} = Folders.create_markers(u, other, ["a"])
    end
  end
end
