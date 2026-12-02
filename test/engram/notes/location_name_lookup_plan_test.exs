defmodule Engram.Notes.LocationNameLookupPlanTest do
  # Release O looks every live note up by its folder row and name alone once
  # names are the only address (`Engram.Notes.Location.at/6`,
  # `names_only?/0`), with no new index: release P drops the stored path
  # keys' `notes_path_live`. The folder part resolves first in its own
  # small statement (`Rows.ids_by_path/3`, covered by `ChainReadsTest` and
  # `WalkIndexCondTest`), so the `notes` statement is a bound-key probe with
  # no walk: god's ship blocker was the walk's planning inside the `notes`
  # statement (MCP get_notes 21 -> 40 ms median on staging).
  #
  # Planned as prod runs it, as `engram_app` under FORCE RLS at the
  # 40-tenant shape (docs/context/notes-generic-plan-mis-pick.md). It runs
  # unnamed (`Keys.lookup?/1`, asserted), so only its custom plan ever runs:
  # a forced generic plan reads the vault (2,179 buffers at 2,000 notes, on
  # `notes_user_vault_path_v2`: the tenant-led index ties under RLS), the
  # 11-02 mis-pick that doc describes, as 0.83.0's path lookup did. The
  # custom plan must drive
  # `notes_name_key_live`, never read the vault's notes, carry no recursive
  # CTE, plan in under 5 ms, and keep its buffers flat as the vault grows
  # 100-fold. Red before O: a vault with no moved folder read
  # `notes_path_live` (`path_id = $n`); red on the walk-in-statement shape:
  # the recursive CTE.
  use Engram.DataCase, async: false

  alias Engram.{Fixtures, Notes, QueryPlan, Repo}
  alias Engram.Notes.{Location, Note}

  @paths ["A/B/x.md", "r.md"]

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

    {:ok, fk} = Engram.Crypto.dek_filter_key(user)
    %{user: user, vault: vault, fk: fk}
  end

  # The lookup as `note_by_path_query` scopes it, as SQL and dumped params.
  defp lookup(user, vault, fk, path) do
    query =
      from(n in Note,
        where:
          n.user_id == ^user.id and n.vault_id == ^vault.id and is_nil(n.deleted_at) and
            n.kind == "note",
        where: ^Location.at(user, fk, vault.id, path, Engram.Notes.Keys.ids?(), false),
        select: n.id
      )

    assert Engram.Notes.Keys.lookup?(query), "the lookup must run unnamed"
    Repo.to_sql(:all, query)
  end

  # `%{path => %{custom: buffers}}`, asserting the plan is bound and, in a
  # big vault, probes the name key (in a 20-note vault the planner rightly
  # reads the vault's few tenant-index rows instead).
  defp measure(user, vault, fk, big?) do
    QueryPlan.fresh!("notes")
    QueryPlan.fresh!("folders")

    Map.new(@paths, fn path ->
      {sql, params} = lookup(user, vault, fk, path)
      # Planned twice: the first plan of a session reads the catalog (40 page
      # reads here), which no warm prod connection pays.
      _ = QueryPlan.rls_plans(user.id, sql, params)
      plans = Map.take(QueryPlan.rls_plans(user.id, sql, params, summary: true), [:custom])

      for {mode, plan} <- plans do
        QueryPlan.assert_notes_reads_bound!(plan, "#{mode} #{path}")

        if big?,
          do: assert(plan =~ "notes_name_key_live", "#{mode} #{path}: no name-key probe\n#{plan}")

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
       %{user: u, vault: v, fk: fk} do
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
    small = measure(u, v, fk, false)
    grow.(660)
    big = measure(u, v, fk, true)

    for path <- @paths, mode <- [:custom] do
      # Flat: a few pages of slack for a deeper index level, never O(vault).
      assert big[path][mode] <= small[path][mode] + 6,
             "#{mode} #{path}: #{small[path][mode]} buffers at 20 notes, #{big[path][mode]} at 2,000"
    end

    for path <- @paths, do: assert({:ok, _} = Notes.get_note(u, v, path))
  end
end
