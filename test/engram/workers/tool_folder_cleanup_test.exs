defmodule Engram.Workers.ToolFolderCleanupTest do
  # async: false: it walks every tenant's vaults, and the flags source and the
  # plugin floor are node-wide.
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.{Folders, Notes, Repo, ServiceConfig}
  alias Engram.Folders.Rows
  alias Engram.Maintenance.Cursor
  alias Engram.Workers.ToolFolderCleanup, as: Run

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    %{user: user, vault: vault}
  end

  # Straight to the rows, as they were stored before creates refused them.
  defp store(user, vault, paths) do
    Repo.with_tenant!(user.id, fn ->
      {:ok, ids} = Rows.ensure_all(user, vault.id, paths)

      Repo.update_all(from(f in Folders.Folder, where: f.id in ^Map.values(ids)),
        set: [explicit: true]
      )
    end)
  end

  defp live(user, vault) do
    {:ok, dek} = Engram.Crypto.get_dek(user)
    rows = Repo.with_tenant!(user.id, fn -> Rows.live_rows(user.id, vault.id) end)
    dek |> Rows.decrypt_tree(rows) |> Enum.map(& &1.path) |> Enum.sort()
  end

  defp run(mode) do
    ServiceConfig.put_override(:tool_folder_cleanup, mode)
    capture_log(fn -> send(self(), {:result, Run.perform(%Oban.Job{})}) end)
  end

  defp plugin_floor(version) do
    ServiceConfig.put_override(:plugin_floor, %{
      "min" => version,
      "update_to" => version,
      "expires_at" => DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601(),
      "reason" => "x"
    })
  end

  @tree ["Ideas", "app/node_modules/a/lib", "app/node_modules/b", "app/src"]

  test "a dry run counts and changes nothing", %{user: u, vault: v} do
    store(u, v, @tree)
    before = live(u, v)
    log = run("dry_run")
    assert_received {:result, :ok}
    assert live(u, v) == before
    # node_modules, a, a/lib, b.
    assert log =~ "tool folder cleanup done failed=0 kept=0 removed=4 vaults=1"
    assert log =~ "node_modules=1"
    refute log =~ "app/"
  end

  test "on deletes tool folders only, and the logged op brings them back", %{user: u, vault: v} do
    store(u, v, @tree)
    before = live(u, v)
    plugin_floor(Run.safe_plugin())
    run("on")
    assert_received {:result, :ok}
    assert live(u, v) == ["Ideas", "app", "app/src"]

    %{"state" => "done", "op_id" => op_id} = Cursor.get("tool_folder_cleanup")
    assert {:ok, _} = Folders.restore_op(u, v, op_id)
    assert live(u, v) == before
  end

  test "a folder with a note under it stays, with the folders above it", %{user: u, vault: v} do
    store(u, v, @tree)
    path = "app/node_modules/a/README.md"

    {:ok, note} =
      Notes.upsert_note(u, v, %{"path" => path, "content" => "hi", "mtime" => 1.0}, actor: "api")

    plugin_floor(Run.safe_plugin())
    log = run("on")
    assert live(u, v) == ["Ideas", "app", "app/node_modules", "app/node_modules/a", "app/src"]
    assert log =~ "kept=2 removed=2"
    assert {:ok, %{path: ^path}} = Notes.get_note_by_id(u, v, note.id)
  end

  test "on refuses while a plugin that would trash them on disk may connect", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, @tree)
    before = live(u, v)
    log = run("on")
    assert_received {:result, {:cancel, :plugin_floor_too_low}}
    assert log =~ "tool folder cleanup cannot run"
    assert live(u, v) == before
  end

  test "a finished run is not repeated; off forgets it", %{user: u, vault: v} do
    store(u, v, @tree)
    run("dry_run")
    refute run("dry_run") =~ "done"
    run("off")
    assert Cursor.get("tool_folder_cleanup") == nil
    assert run("dry_run") =~ "removed=4"
  end
end
