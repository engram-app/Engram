defmodule Engram.Notes.LocationNameLookupPlanTest do
  # Release O looks every live note up by its folder row and name alone once
  # names are the only address (`Engram.Notes.Location.at_any/7`,
  # `names_only?/0`): release P drops the stored path
  # keys' `notes_path_live`. The folder part resolves first in its own
  # small statement (`Rows.ids_by_path/3`, covered by `ChainReadsTest` and
  # `WalkIndexCondTest`), so the `notes` statement is a bound-key probe with
  # no walk: god's ship blocker was the walk's planning inside the `notes`
  # statement (MCP read_notes 21 -> 40 ms median on staging).
  #
  # Planned as prod runs it, as `engram_app` under FORCE RLS at the
  # 40-tenant shape (docs/context/notes-generic-plan-mis-pick.md). It runs
  # unnamed (`Keys.lookup?/1`, asserted), so only its custom plan ever runs:
  # a forced generic plan reads the vault (2,179 buffers at 2,000 notes, on
  # `notes_user_vault_path_v2`: the tenant-led index ties under RLS), the
  # 11-02 mis-pick that doc describes, as 0.83.0's path lookup did. The
  # custom plan must drive
  # `notes_by_name_key_live`, never read the vault's notes, carry no recursive
  # CTE, plan in under 5 ms, and keep its buffers flat as the vault grows
  # 100-fold. Red before O: a vault with no moved folder read
  # `notes_path_live` (`path_id = $n`); red on the walk-in-statement shape:
  # the recursive CTE.
  use Engram.DataCase, async: false

  alias Engram.{Fixtures, Notes, QueryPlan, QueryRecorder, Repo}
  alias Engram.Notes.Location

  @paths ["A/B/x.md", "r.md"]

  # The outer read, as an index scan or a bitmap of the same index.
  @by_pkey ~r/Index Scan using notes_pkey on notes n0|Bitmap Heap Scan on notes n0[^>]*->  Bitmap Index Scan on notes_pkey/

  setup do
    # Release O reads by name alone only where names are the only address
    # (`Location.names_only?/0`): the keyless shape, a valid
    # `notes_name_live`, the `note_name` ledger done (the suite's default).
    :ok = Engram.KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = Engram.ServiceConfig.put_override(:path_write_gate, true)
    true = Location.names_only?()

    for col <- ~w(user_id vault_id),
        do: Repo.query!("ALTER TABLE notes ALTER COLUMN #{col} SET (n_distinct = 40)")

    on_exit(fn ->
      for col <- ~w(user_id vault_id),
          do: Repo.query!("ALTER TABLE notes ALTER COLUMN #{col} RESET (n_distinct)")
    end)

    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)

    for path <- @paths,
        do:
          {:ok, _} =
            Notes.upsert_note(user, vault, %{"path" => path, "content" => path}, actor: "api")

    %{user: user, vault: vault}
  end

  # The lookup `note_by_path_query` really sends, as SQL and dumped params.
  defp lookup(user, vault, path) do
    assert [%{sql: sql, params: params}] =
             path_lookups(fn -> assert Notes.note_exists?(user, vault, path) end)

    assert_unnamed!(sql)
    {sql, params}
  end

  # A named statement may go generic, and that plan reads the vault.
  defp assert_unnamed!(sql) do
    named =
      Repo.query!("SELECT 1 FROM pg_prepared_statements WHERE statement = $1", [sql]).num_rows

    assert named == 0, "the lookup must run unnamed\n#{sql}"
  end

  # This process's by-name reads of one note (`n0`), in the order sent.
  defp path_lookups(fun) do
    {_, queries} = QueryRecorder.record(fun)
    me = self()

    Enum.filter(
      queries,
      &(&1.pid == me and &1.sql =~ ~r/^SELECT .*FROM "notes" AS n0.*m\.name_key = /s)
    )
  end

  # `%{path => %{custom: buffers}}`, asserting the plan is bound and, in a
  # big vault, probes the name key (in a 20-note vault the planner rightly
  # reads the vault's few tenant-index rows instead).
  defp measure(user, vault, big?) do
    QueryPlan.fresh!("notes")
    QueryPlan.fresh!("folders")

    Map.new(@paths, fn path ->
      {sql, params} = lookup(user, vault, path)
      # Planned twice: the first plan of a session reads the catalog (40 page
      # reads here), which no warm prod connection pays.
      _ = QueryPlan.rls_plans(user.id, sql, params)
      plans = Map.take(QueryPlan.rls_plans(user.id, sql, params, summary: true), [:custom])

      for {mode, plan} <- plans do
        if big? do
          QueryPlan.assert_notes_reads_bound!(plan, "#{mode} #{path}")
          assert plan =~ "notes_by_name_key_live", "#{mode} #{path}: no name-key probe\n#{plan}"
          assert plan =~ @by_pkey, "#{mode} #{path}: not by primary key\n#{plan}"
        end

        refute plan =~ "notes_path_live", "#{mode} #{path}: reads a path key\n#{plan}"
        refute sql =~ "RECURSIVE", "#{path}: the walk is back in the notes statement\n#{sql}"
        # Coarse (a loaded box plans slower): the walk-in-statement shape
        # planned at 7.1-7.5 ms on staging, the keyed probe at about 1 ms.
        assert QueryPlan.planning_ms(plan) < 5.0, "#{mode} #{path}: planning\n#{plan}"
      end

      {path, Map.new(plans, fn {mode, plan} -> {mode, QueryPlan.buffers(plan)} end)}
    end)
  end

  test "the by-name lookup is bounded: index probes only, flat buffers as the vault grows",
       %{user: u, vault: v} do
    # A vault of 20 notes, then of 2,000: siblings of the looked-up note,
    # notes in other folders and at the root, all named (as every writer
    # since S2 leaves them).
    grow = fn n ->
      entries =
        for i <- 1..n,
            dir <- ["A/B/", "C/", ""],
            do: %{path: "#{dir}g#{System.unique_integer([:positive])}-#{i}.md"}

      _ = Fixtures.insert_notes!(u, v, entries)
    end

    grow.(6)
    small = measure(u, v, false)
    grow.(660)
    big = measure(u, v, true)

    for path <- @paths, mode <- [:custom] do
      # Flat: a few pages of slack for a deeper index level, never O(vault).
      assert big[path][mode] <= small[path][mode] + 6,
             "#{mode} #{path}: #{small[path][mode]} buffers at 20 notes, #{big[path][mode]} at 2,000"
    end

    for path <- @paths, do: assert({:ok, _} = Notes.get_note(u, v, path))
  end

  # Each caller shapes the lookup its own way (a row lock, the body and tail
  # joins, a pinned id, a few columns), and an unanalyzed vault is where the
  # custom plan, the only one this lookup runs, read every note (Engram#3170).
  # No read may be driven by the vault. The outer one need not be on the primary
  # key: the RLS policy's own `user_id` lets a small table tie it with a
  # user-led index holding the id (12 buffers for a rename's two paths).
  test "no caller's lookup reads a never-analyzed vault",
       %{user: u, vault: analyzed} do
    # Statistics of a table with notes in it: ANALYZEd at two rows, any plan
    # that reads all of `notes` looks free (the doc's limit, a new database).
    _ = Fixtures.insert_notes!(u, analyzed, for(i <- 1..1000, do: %{path: "g#{i}.md"}))
    :ok = Fixtures.key_notes!(analyzed)
    :ok = QueryPlan.fresh!("notes")
    v = insert(:vault, user: u)
    _ = Fixtures.insert_notes!(u, v, for(i <- 1..1000, do: %{path: "g#{i}.md"}))
    :ok = Fixtures.key_notes!(v)

    # Two notes already there, so the inner `name_key` probe finds one.
    for p <- ["a.md", "F/b.md"], do: put!(u, v, p)

    callers = [
      {"get_note", fn -> assert {:ok, _} = Notes.get_note(u, v, "F/b.md") end},
      {"get_note_for_update",
       fn ->
         Repo.with_tenant!(u.id, fn ->
           assert {:ok, _} = Notes.get_note_for_update(u, v, "a.md")
         end)
       end},
      {"get_note_for_update, no note",
       fn ->
         Repo.with_tenant!(u.id, fn ->
           assert {:error, :not_found} = Notes.get_note_for_update(u, v, "none.md")
         end)
       end},
      {"upsert, new", fn -> put!(u, v, "new.md") end},
      {"upsert, there", fn -> put!(u, v, "a.md", "changed") end},
      {"rename onto a held path",
       fn -> assert {:error, :conflict} = Notes.rename_note(u, v, "a.md", "F/b.md") end},
      {"rename", fn -> assert {:ok, _} = Notes.rename_note(u, v, "a.md", "c.md") end},
      {"delete", fn -> assert :deleted = Notes.delete_note_reporting(u, v, "c.md") end},
      {"delete, no note", fn -> assert :absent = Notes.delete_note_reporting(u, v, "c.md") end}
    ]

    for {caller, fun} <- callers do
      sent = path_lookups(fun)
      assert sent != [], "#{caller}: no by-name lookup recorded"

      for %{sql: sql, params: params} <- sent do
        assert_unnamed!(sql)
        %{custom: plan} = QueryPlan.rls_plans(u.id, sql, params)
        diag = "#{caller}\n#{sql}\n#{plan}"
        refute plan =~ ~r/ on notes(_\w+| \w+) [^\n]*\n\s*Index Cond: [^\n]*vault_id = /, diag

        assert plan =~
                 ~r/notes_by_name_key_live on notes m\b|Bitmap Index Scan on notes_by_name_key_live/,
               diag

        assert QueryPlan.buffers(plan) <= 40, diag
      end
    end
  end

  defp put!(u, v, path, content \\ "x") do
    {:ok, note} =
      Notes.upsert_note(u, v, %{"path" => path, "content" => content}, actor: "api")

    note
  end
end
