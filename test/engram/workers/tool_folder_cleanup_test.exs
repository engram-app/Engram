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

  # As if this release's own floor were the safe plugin (`safe_plugin/0`).
  @floor_raised [safe_plugin: Engram.PluginVersion.compiled_minimum()]

  defp run(mode, opts \\ @floor_raised) do
    ServiceConfig.put_override(:tool_folder_cleanup, mode)
    capture_log(fn -> send(self(), {:result, Run.tick(opts)}) end)
  end

  defp on_query(pattern, fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:engram, :repo, :query],
      fn _, _, %{query: sql} = meta, _ -> if self() == me and sql =~ pattern, do: fun.(meta) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # The statement that asks which folders hold a live note or file.
  @content_check ~r/unnest.*"folder_ref_id" = |"folder_ref_id" = ANY/s

  defp op_id, do: Cursor.get("tool_folder_cleanup")["op_id"]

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

  test "a dry run counts what on removes, a bounded page of folders a read", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, for(i <- 1..12, do: "app/node_modules/p#{i}/lib"))
    note = %{"path" => "app/node_modules/p3/lib/README.md", "content" => "hi", "mtime" => 1.0}
    {:ok, _} = Notes.upsert_note(u, v, note, actor: "api")

    # Runs in this process (`on_query/2`).
    on_query(@content_check, fn %{params: params} ->
      ids = params |> Enum.filter(&is_list/1) |> Enum.map(&length/1) |> Enum.max()
      Process.put(:most_ids, max(ids, Process.get(:most_ids, 0)))
    end)

    # lib, p3 and node_modules stay; 11 lib and 11 p go.
    assert run("dry_run", rows: 5) =~ "done failed=0 kept=3 removed=22 vaults=1"
    assert Process.get(:most_ids) == 5
    assert run("on", [rows: 5] ++ @floor_raised) =~ "done failed=0 kept=3 removed=22 vaults=1"
  end

  # Red before: `= ANY(ids)`, which can plan as a read of the whole vault for a page of 1,000.
  test "the check for notes and files is one index probe a folder", %{user: u, vault: v} do
    store(u, v, @tree)
    note = %{"path" => "Ideas/n.md", "content" => "hi", "mtime" => 1.0}
    {:ok, note} = Notes.upsert_note(u, v, note, actor: "api")
    file = %{"path" => "Ideas/f.png", "content_base64" => Base.encode64("x")}
    {:ok, file} = Engram.Attachments.upsert_attachment(u, v, file)
    # Spread over folders, as in prod: with all in one, any plan finds a row at once.
    folders = for _ <- 1..100, do: Engram.FolderRows.insert!(u, v, :crypto.strong_rand_bytes(32))
    for id <- folders, do: Engram.Fixtures.clone_note!(note.id, 20, %{"folder_ref_id" => id})
    Engram.Fixtures.clone_file!(file.id, 2_000, folders)

    me = self()
    on_query(@content_check, fn %{query: sql} -> send(me, {:sql, sql}) end)
    run("dry_run")

    for table <- ["notes", "attachments"] do
      assert_received {:sql, sql}
      assert sql =~ ~s(FROM "#{table}")
      plan = Engram.QueryPlan.generic_plan(sql, analyze: [table], fresh: true, seqscan: true)
      assert plan =~ ~r/Index Cond: \(+vault_id = \$\d+\) AND .*folder_ref_id = /
      refute plan =~ "folder_ref_id = ANY"
    end
  end

  # A reused plan is costed for an average vault: under row security it reads the
  # whole vault once per folder (docs/context/notes-generic-plan-mis-pick.md).
  test "the check for notes and files is planned on every call", %{user: u, vault: v} do
    store(u, v, @tree)
    me = self()
    on_query(@content_check, fn %{query: sql} -> send(me, {:sql, sql}) end)
    run("dry_run")

    for table <- ["notes", "attachments"] do
      assert_received {:sql, sql}
      assert sql =~ ~s(FROM "#{table}")
      named = "SELECT count(*) FROM pg_prepared_statements WHERE statement = $1"
      assert Repo.query!(named, [sql]).rows == [[0]], "#{table}: ran as a named statement"
    end
  end

  test "a dry run counts the folders above an unreadable name as kept, as on does", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, ["app/node_modules/a/lib", "app/node_modules/b"])

    Repo.with_tenant!(u.id, fn ->
      %{"app/node_modules/a/lib" => id} = Rows.ids_by_path(u, v.id, ["app/node_modules/a/lib"])

      Repo.update_all(from(f in Folders.Folder, where: f.id == ^id),
        set: [name_ciphertext: <<0>>]
      )
    end)

    # node_modules and a stay above it; b goes.
    assert run("dry_run") =~ "done failed=0 kept=2 removed=1 vaults=1"
    assert run("on") =~ "done failed=0 kept=2 removed=1 vaults=1"
  end

  test "on deletes tool folders only, and the logged op brings them back", %{user: u, vault: v} do
    store(u, v, @tree)
    before = live(u, v)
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

    log = run("on")
    assert live(u, v) == ["Ideas", "app", "app/node_modules", "app/node_modules/a", "app/src"]
    assert log =~ "kept=2 removed=2"
    assert {:ok, %{path: ^path}} = Notes.get_note_by_id(u, v, note.id)
  end

  # As if the owners' new minimum was set long enough ago for every node.
  defp settle do
    Repo.update_all(
      from(o in Engram.Billing.UserLimitOverride, where: o.key == "min_plugin_version"),
      [set: [set_at: DateTime.add(DateTime.utc_now(:second), -120)]],
      skip_tenant_check: true
    )
  end

  defp refused?(user, version),
    do: match?({:error, _}, Engram.ClientGate.check(user, version, true))

  # Red before: `on` refused for everybody until the whole fleet's floor moved.
  test "on shuts out the owner's old plugins first and deletes at a later tick", ctx do
    %{user: u, vault: v} = ctx
    {:ok, bystander} = Engram.Fixtures.user_with_dek_fixture()
    store(u, v, @tree)
    store(bystander, insert(:vault, user: bystander), ["Ideas"])
    before = live(u, v)
    EngramWeb.Endpoint.subscribe("user_socket:#{u.id}")
    # A floor that can expire does not count: the delete does not.
    plugin_floor(Run.safe_plugin())
    log = run("on", [])
    assert_received {:result, :ok}
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}
    assert log =~ "waiting or failed vaults are tried again"
    assert log =~ "removed=0 vaults=1 waiting=1"
    assert live(u, v) == before

    ServiceConfig.put_override(:plugin_floor, nil)
    assert refused?(u, "1.46.1")
    refute refused?(u, Run.safe_plugin())
    refute refused?(bystander, "1.46.1")

    # Too soon: a node may still admit an old one. However often it waits.
    for _ <- 1..4, do: run("on", [])
    assert live(u, v) == before

    settle()
    assert run("on", []) =~ "done failed=0 kept=0 removed=4 vaults=1 waiting=0"
    assert live(u, v) == ["Ideas", "app", "app/src"]
    assert refused?(u, "1.46.1")
    assert {:ok, _} = Folders.restore_op(u, v, op_id())
    assert live(u, v) == before
  end

  test "an owner with nothing to delete keeps an old plugin, and a dry run asks nobody", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, ["app/node_modules"])
    run("dry_run", [])
    refute refused?(u, "1.46.1")

    note = %{"path" => "app/node_modules/README.md", "content" => "hi", "mtime" => 1.0}
    {:ok, _} = Notes.upsert_note(u, v, note, actor: "api")
    assert run("on", []) =~ "done failed=0 kept=1 removed=0 vaults=1 waiting=0"
    refute refused?(u, "1.46.1")
  end

  defp folder_limit(user, n) do
    insert(:user_limit_override, user: user, key: "folders_cap", value: %{"v" => n})
    # The sandbox never commits, so the table's NOTIFY cannot.
    Engram.Billing.OverrideCache.evict(user.id)
  end

  test "a vault over its folder limit loses every empty folder, and undo works", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, ["Ideas/Old", "Work/Done", "app/node_modules/a"])
    note = %{"path" => "Work/Notes/n.md", "content" => "hi", "mtime" => 1.0}
    {:ok, _} = Notes.upsert_note(u, v, note, actor: "api")
    before = live(u, v)
    folder_limit(u, 3)

    dry = run("dry_run")
    assert dry =~ "done failed=0 kept=2 removed=6 vaults=1"
    assert dry =~ "over-limit=6"
    refute dry =~ "Ideas"
    assert live(u, v) == before

    log = run("on")
    assert log =~ "done failed=0 kept=2 removed=6 vaults=1"
    refute log =~ "Ideas"
    assert live(u, v) == ["Work", "Work/Notes"]
    assert {:ok, _} = Folders.restore_op(u, v, op_id())
    assert live(u, v) == before
  end

  test "a vault at its limit keeps its ordinary empty folders", %{user: u, vault: v} do
    store(u, v, @tree)
    folder_limit(u, length(live(u, v)))
    run("on")
    assert live(u, v) == ["Ideas", "app", "app/src"]
  end

  test "an over-limit vault keeps the folders above an unreadable name", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, ["Ideas/Old/Lost", "Work"])

    Repo.with_tenant!(u.id, fn ->
      %{"Ideas/Old/Lost" => id} = Rows.ids_by_path(u, v.id, ["Ideas/Old/Lost"])

      Repo.update_all(from(f in Folders.Folder, where: f.id == ^id),
        set: [name_ciphertext: <<0>>]
      )
    end)

    folder_limit(u, 1)
    assert run("on") =~ "done failed=0 kept=2 removed=1 vaults=1"
    assert live(u, v) == ["Ideas", "Ideas/Old"]
  end

  test "a finished run is not repeated; off forgets it", %{user: u, vault: v} do
    store(u, v, @tree)
    run("dry_run")
    refute run("dry_run") =~ "done"
    run("off")
    assert Cursor.get("tool_folder_cleanup") == nil
    assert run("dry_run") =~ "removed=4"
  end

  test "one transaction deletes a bounded page, and undo takes all of it back", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, for(i <- 1..12, do: "app/node_modules/p#{i}/lib"))
    before = live(u, v)
    me = self()

    on_query(
      ~r/^UPDATE "folders".*"delete_op_id"/s,
      &send(me, {:rows, elem(&1.result, 1).num_rows})
    )

    run("on", [rows: 5] ++ @floor_raised)
    assert live(u, v) == ["app"]
    # 12 lib, 12 p, node_modules.
    assert for(_ <- 1..7, do: assert_received({:rows, _})) |> Enum.map(&elem(&1, 1)) ==
             [5, 5, 2, 5, 5, 2, 1]

    assert {:ok, _} = Folders.restore_op(u, v, op_id())
    assert live(u, v) == before
  end

  test "a folder renamed out of a tool folder during the run stays", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, ["app/node_modules", "app/node_modules/a"])
    test = self()

    # After the worker listed the vault, before its first page.
    on_query(~r/FOR NO KEY UPDATE/, fn _ ->
      if Process.put(:renamed, true) == nil do
        {:ok, _} = Folders.rename(u, v, "app/node_modules", "app/Kept")
        send(test, :renamed)
      end
    end)

    run("on")
    assert_received :renamed
    assert live(u, v) == ["app", "app/Kept", "app/Kept/a"]
  end

  test "a stopped run logs the op that undoes it", %{user: u, vault: v} do
    other = insert(:vault, user: u)
    for vault <- [v, other], do: store(u, vault, @tree)

    on_query(~r/^UPDATE "folders".*"delete_op_id"/s, fn _ ->
      ServiceConfig.put_override(:tool_folder_cleanup, "off")
    end)

    log = run("on")
    op = op_id()
    assert log =~ "tool folder cleanup started"
    assert log =~ "tool folder cleanup stopped failed=0 kept=0 removed=4 vaults=1"
    assert length(String.split(log, op)) >= 4
    assert Enum.sort([length(live(u, v)), length(live(u, other))]) == [3, 7]
  end

  test "a run cut short goes on after the last vault it finished", %{user: u, vault: v} do
    other = insert(:vault, user: u)
    for vault <- [v, other], do: store(u, vault, @tree)
    [first, second] = Enum.sort_by([v, other], & &1.id)
    totals = %{"vaults" => 1, "removed" => 4, "kept" => 0, "failed" => 0}

    Cursor.put("tool_folder_cleanup", %{
      "mode" => "on",
      "state" => "running",
      "op_id" => Ecto.UUID.generate(),
      "walks" => 1,
      "after" => first.id,
      "totals" => totals
    })

    assert run("on") =~ "tool folder cleanup done failed=0 kept=0 removed=8 vaults=2"
    assert length(live(u, first)) == 7
    assert live(u, second) == ["Ideas", "app", "app/src"]
  end

  test "a vault that fails half way counts and names what is gone", %{user: u, vault: v} do
    store(u, v, ["app/node_modules/a", "app/node_modules/b"])

    # Dies on the last page, the top folder's.
    Repo.query!("""
    CREATE FUNCTION pg_temp.cut() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RAISE EXCEPTION 'cut'; END $$
    """)

    [top] =
      Repo.with_tenant!(u.id, fn ->
        ids = Engram.Folders.Rows.ids_by_path(u, v.id, ["app/node_modules"])
        Map.values(ids)
      end)

    Repo.query!("""
    CREATE TRIGGER cut BEFORE UPDATE ON folders FOR EACH ROW
    WHEN (OLD.id = '#{top}' AND NEW.deleted_at IS NOT NULL) EXECUTE FUNCTION pg_temp.cut()
    """)

    log = run("on", [rows: 1] ++ @floor_raised)
    assert live(u, v) == ["app", "app/node_modules"]

    vault_line =
      log |> String.split("\n") |> Enum.find(&(&1 =~ "cleanup vault failed=1 removed=2"))

    assert vault_line =~ Engram.Crypto.HMAC.hash_id(to_string(v.id))
    assert vault_line =~ op_id()
  end

  test "a vault that fails is tried again, three walks at most", %{user: u, vault: v} do
    store(u, v, @tree)

    Repo.with_tenant!(u.id, fn ->
      Repo.update_all(from(x in Engram.Accounts.User, where: x.id == ^u.id),
        set: [encrypted_dek: <<1>>]
      )
    end)

    Engram.Crypto.DekCache.invalidate(u.id)
    assert run("dry_run") =~ "failed vaults are tried again"
    refute run("dry_run") =~ "done"
    assert run("dry_run") =~ "tool folder cleanup done failed=1"
    assert run("dry_run") == ""
  end

  # Red before: the delete ran after a count of 0, with no minimum set.
  test "a folder emptied after the count is not deleted beside old plugins", ctx do
    %{user: u, vault: v} = ctx
    store(u, v, ["app/node_modules"])
    path = "app/node_modules/README.md"
    note = %{"path" => path, "content" => "hi", "mtime" => 1.0}
    {:ok, _} = Notes.upsert_note(u, v, note, actor: "api")

    # The count's last read has its answer; the note goes right after it.
    on_query(~r/FROM "attachments".*unnest|unnest.*FROM "attachments"/s, fn _ ->
      if Process.put(:emptied, true) == nil, do: :ok = Notes.delete_note(u, v, path)
    end)

    assert run("on", []) =~ "done failed=0 kept=1 removed=0 vaults=1"
    assert Process.get(:emptied)
    assert "app/node_modules" in live(u, v)
    refute refused?(u, "1.46.1")
  end
end
