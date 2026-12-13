defmodule Engram.Backfill.TenantScanTest do
  @moduledoc """
  The regression guard for #1349.

  The bug — a cross-tenant discovery read that returns zero rows under prod's
  FORCE ROW LEVEL SECURITY — is **invisible to a direct assertion here**,
  because the dev/CI Postgres user is a superuser and bypasses RLS regardless
  of FORCE. Asserting "the backfill found the rows" would pass on both the
  fixed and the broken version.

  So these assert the *structural* property instead: a discovery scan must
  never read a tenant table outside a tenant context. `Engram.Repo` already
  emits `[:engram, :repo, :tenant_check_skipped]` whenever
  `skip_tenant_check: true` is used, so listening for that event detects the
  broken shape on any Postgres role.
  """
  use Engram.DataCase, async: false

  import Ecto.Query
  import Engram.Fixtures

  alias Engram.Backfill.TenantScan
  alias Engram.Crypto
  alias Engram.Notes.Note
  alias Engram.Onboarding
  alias Engram.QueryRecorder
  alias Engram.Repo

  setup do
    user = insert(:user)
    {:ok, user} = Crypto.ensure_user_dek(user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "TenantScan", Ecto.UUID.generate())

    %{user: user, vault: vault}
  end

  defp capture_skips(fun) do
    handler_id = "tenant-skip-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler_id,
      [:engram, :repo, :tenant_check_skipped],
      fn _e, _m, meta, _c -> send(parent, {:skipped, meta[:table]}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    fun.()
    drain_skips([])
  end

  defp drain_skips(acc) do
    receive do
      {:skipped, table} -> drain_skips([table | acc])
    after
      0 -> Enum.uniq(acc)
    end
  end

  # 12-03 audit F7: every walk over users loaded one list of every user id
  # (1M users, one 1M-element list per hourly run). Red before: one
  # unbounded `SELECT id FROM users`, and no `stream_user_ids/0`.
  describe "user ids in keyset pages" do
    setup do
      Application.put_env(:engram, :tenant_scan_user_page, 2)
      on_exit(fn -> Application.delete_env(:engram, :tenant_scan_user_page) end)
      for _ <- 1..4, do: insert(:user)
      :ok
    end

    test "flat_map_users reads users a page at a time" do
      all = Repo.all(from(u in Engram.Accounts.User, order_by: u.id, select: u.id))
      assert length(all) >= 5

      {seen, queries} =
        QueryRecorder.record(fn -> TenantScan.flat_map_users(fn uid -> [uid] end) end)

      assert seen == all

      me = self()
      reads = for %{pid: ^me, sql: sql} <- queries, sql =~ ~s(FROM "users"), do: sql

      assert length(reads) >= 3, Enum.join(reads, "\n")
      assert Enum.all?(reads, &(&1 =~ "LIMIT")), Enum.join(reads, "\n")
    end

    test "stream_user_ids is lazy and in key order, the order user_ids returns" do
      all = Repo.all(from(u in Engram.Accounts.User, order_by: u.id, select: u.id))

      {first, queries} =
        QueryRecorder.record(fn -> TenantScan.stream_user_ids() |> Enum.take(1) end)

      me = self()
      assert first == Enum.take(all, 1)
      assert [_] = for(%{pid: ^me, sql: sql} <- queries, sql =~ ~s(FROM "users"), do: sql)

      assert Enum.to_list(TenantScan.stream_user_ids()) == all
      assert TenantScan.user_ids() == all
    end
  end

  test "flat_map_users runs its function inside a tenant context", %{user: user} do
    tenants =
      TenantScan.flat_map_users(fn user_id -> [{user_id, Process.get(:engram_tenant)}] end)

    assert {user.id, user.id} in tenants,
           "fun must see app.current_tenant set to the user it was called for"
  end

  test "flat_map_users can read a tenant table with no skip_tenant_check", %{
    user: user,
    vault: vault
  } do
    insert_note!(user, vault, %{"content" => "x"})

    skipped =
      capture_skips(fn ->
        rows = TenantScan.flat_map_users(fn _uid -> Repo.all(from(n in Note, select: n.id)) end)
        refute rows == []
      end)

    assert skipped == [], "reading inside a tenant context must not bypass the guard"
  end

  # One per backfill. NOTE the coverage boundary: this detects the *Ecto*
  # route to a cross-tenant read, because `prepare_query/3` — and therefore the
  # telemetry — only fires for Ecto.Query operations. The onboarding backfill's
  # pre-#1349 shape was `Repo.query!` raw SQL, which bypasses that callback
  # entirely and would NOT trip this assertion. That route is covered instead
  # by raw_sql_tenant_table_lint_test.exs, whose allowlist entry for this file
  # #1349 deleted — so reverting to raw SQL now fails there. Between the two
  # lints and this test, both routes are closed; neither closes both.
  for {label, mod, fun} <- [
        {"onboarding", Onboarding.Backfill, :first_vault_created},
        {"crdt_state seed", Engram.Workers.BackfillCrdtState, :enqueue_missing},
        {"crdt_head warm", Engram.Workers.BackfillCrdtHead, :enqueue_all},
        # Its discovery is DataMigrations.any_row?/1.
        {"index versions", Engram.DataMigrations.IndexVersions, :run_pass},
        {"envelope format", Engram.Workers.ReencodeEnvelopes, :enqueue_missing}
      ] do
    test "#{label} backfill discovery never reads a tenant table cross-tenant", %{
      user: user,
      vault: vault
    } do
      insert_note!(user, vault, %{"content" => "discoverable"})

      skipped = capture_skips(fn -> apply(unquote(mod), unquote(fun), []) end)

      assert skipped == [],
             "#{unquote(label)} discovery bypassed the tenant guard on #{inspect(skipped)} — " <>
               "on prod those reads return zero rows under FORCE RLS (#1349)"
    end
  end

  # #2276: the same discoveries bound rows READ per statement. Each statement
  # reading `notes` is an id window or confined to one window's ids; "every
  # (user, vault) with a matching note" in one DISTINCT walked the table.
  for {label, mod, fun} <- [
        {"crdt_state seed", Engram.Workers.BackfillCrdtState, :enqueue_missing},
        {"crdt_head warm", Engram.Workers.BackfillCrdtHead, :enqueue_all},
        {"index versions", Engram.DataMigrations.IndexVersions, :run_pass}
      ] do
    test "#{label} discovery reads notes one id window at a time", %{user: user, vault: vault} do
      insert_note!(user, vault, %{"content" => "discoverable"})

      {_, queries} = QueryRecorder.record(fn -> apply(unquote(mod), unquote(fun), []) end)

      assert QueryRecorder.unwindowed(queries, "notes", 1_000) == []
    end
  end

  # The executing-user skip is per job kind: ReconcileNotePayloads runs a
  # heal (`mode: "heal"`) and an `n` backfill (`mode: "n"`) for the same
  # user, and one running must not turn the other's enqueue into a no-op.
  describe "enqueue_users/2 and a moded worker" do
    alias Engram.Workers.ReconcileNotePayloads

    defp executing!(args) do
      args
      |> ReconcileNotePayloads.new()
      |> Repo.insert!()
      |> then(fn job ->
        Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])
      end)
    end

    test "a running n job does not skip a heal, and a running heal skips a heal", %{user: user} do
      executing!(%{"user_id" => user.id, "mode" => "n"})
      assert TenantScan.enqueue_users(ReconcileNotePayloads, [user.id]) == 1

      assert [%{args: %{"mode" => "heal"}}] =
               Repo.all(from(j in Oban.Job, where: j.state == "available"))

      Repo.delete_all(from(j in Oban.Job))
      executing!(%{"user_id" => user.id})
      assert TenantScan.enqueue_users(ReconcileNotePayloads, [user.id]) == 1
      assert Repo.all(from(j in Oban.Job, where: j.state == "available")) == []
    end
  end
end
