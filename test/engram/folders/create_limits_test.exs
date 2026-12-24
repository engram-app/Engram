defmodule Engram.Folders.CreateLimitsTest do
  # One import left 56k empty folders in a free vault (prod, 2026-12-23), most
  # from dependency trees. A create refuses folders only tools make, and new
  # ones past the plan's cap; whatever a vault already holds stays.
  use Engram.DataCase, async: true

  alias Engram.{Billing, Folders, Notes, Repo}
  alias Engram.Folders.ToolFolders

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp cap(user, n) do
    insert(:user_limit_override, user: user, key: "explicit_folders_cap", value: %{"v" => n})
    Billing.OverrideCache.evict(user.id)
  end

  defp explicit(user, vault), do: Enum.sort(Engram.Fixtures.explicit_folders(user, vault))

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

    test "a vault over the cap keeps its folders and takes notes", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["a", "b"])
      cap(u, 1)

      assert {:ok, _} =
               Notes.upsert_note(
                 u,
                 v,
                 %{"path" => "New/a.md", "content" => "hi", "mtime" => 1.0},
                 actor: "api"
               )

      assert explicit(u, v) == ["a", "b"]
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

    test "a folder with a note or file under it does not count", %{user: u, vault: v} do
      cap(u, 1)
      assert {:ok, %{rejected: []}} = Folders.create_markers(u, v, ["a"])

      {:ok, _} =
        Notes.upsert_note(
          u,
          v,
          %{"path" => "a/deep/n.md", "content" => "hi", "mtime" => 1.0},
          actor: "api"
        )

      assert {:ok, reply} = Folders.create_markers(u, v, ["b", "c"])
      assert Enum.map(reply.folders, & &1.name) == ["b"]
      assert reply.rejected == ["c"]
    end

    test "a limit that cannot be read allows no new folder", %{user: u, vault: v} do
      cap(u, "2")
      assert {:ok, %{folders: [], reason: :folder_limit}} = Folders.create_markers(u, v, ["a"])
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
