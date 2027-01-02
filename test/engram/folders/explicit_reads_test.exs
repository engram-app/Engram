defmodule Engram.Folders.ExplicitReadsTest do
  # S6 step 4, phase 1 (Engram#2523): folder listings read explicit folders
  # from `folders.explicit`, not from the `kind = 'folder'` marker rows, and
  # an id a listing hands out resolves for the id-keyed folder operations.
  # No writer inserts a marker; an older release's (`Fixtures.insert_marker!/4`)
  # is read too until the `folder_table` ledger has flagged its folder.
  use Engram.DataCase, async: false

  # Tagged: marker rows, which prod no longer holds.
  setup {Engram.Fixtures, :shape_by_tag}

  alias Engram.{DataMigrations, FolderRows, Notes, QueryPlan, QueryRecorder, Repo}
  alias Engram.DataMigrations.FolderTable
  alias Engram.Folders.Rows
  alias Engram.MCP.Handlers

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp put_note(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "# T\n\nbody"}, actor: "api")

    note
  end

  # An explicit folder row with no live marker: what every create leaves.
  defp explicit_without_marker!(user, vault, folder) do
    {:ok, %{folders: [%{id: id}]}} = Notes.create_folder_markers(user, vault, [folder])
    assert FolderRows.tree(user)[folder].explicit
    id
  end

  defp payload_ids(user, vault),
    do: Map.new(Notes.folders_payload(user, vault), &{&1.name, &1.id})

  describe "listings read folders.explicit" do
    test "listings read the flag: an explicit row with no marker is listed everywhere",
         %{user: u, vault: v} do
      id = explicit_without_marker!(u, v, "Empty/Inner")

      assert {:ok, ["Empty/Inner"]} = Notes.list_explicit_folders(u, v)
      {:ok, counts} = Notes.list_folders_with_counts(u, v)
      assert %{"Empty/Inner" => 0} = Map.new(counts, &{&1.folder, &1.count})
      assert payload_ids(u, v)["Empty/Inner"] == id
      assert {:ok, ["Empty/Inner"]} = Notes.resolve_folder_markers(u, v, [id])
    end

    test "a folder only derived from notes is not explicit", %{user: u, vault: v} do
      put_note(u, v, "Derived/n.md")

      assert {:ok, []} = Notes.list_explicit_folders(u, v)
      assert payload_ids(u, v) == %{"Derived" => nil}
    end

    @tag :mid_upgrade_shape
    test "a marker made after its folder's row: the row's id is listed, both ids resolve", ctx do
      %{user: u, vault: v} = ctx
      put_note(u, v, "D/n.md")
      row = FolderRows.tree(u)["D"].id
      [%{id: marker}] = Engram.Fixtures.insert_markers!(u, v, ["D"])
      assert marker != row

      assert payload_ids(u, v)["D"] == row
      # The previous release listed the marker's id: an SPA still holding it works.
      assert {:ok, ["D", "D"]} = Notes.resolve_folder_markers(u, v, [row, marker])
      assert {:ok, %{notes: [_]}} = Notes.list_folder_notes_by_id(u, v, marker)
      assert {:ok, %{notes: [_]}} = Notes.list_folder_notes_by_id(u, v, row)
    end

    test "a non-explicit folder row's id, a malformed id and another vault's id are not found",
         %{user: u, vault: v} do
      put_note(u, v, "D/n.md")
      derived = FolderRows.tree(u)["D"].id
      other = insert(:vault, user: u)
      elsewhere = explicit_without_marker!(u, other, "X")

      for id <- [derived, "not-a-uuid", elsewhere] do
        assert {:error, {:not_found, ^id}} = Notes.resolve_folder_markers(u, v, [id])
      end
    end

    # A self-host whose `folder_table` ledger is still open. An empty folder
    # missing from a listing is one the plugin may trash on disk, so a marker
    # the ledger has not reached is listed beside the folders made since.
    test "an open ledger: an unflagged marker is listed everywhere", %{user: u, vault: v} do
      Engram.ServiceConfig.put_override(:explicit_folders_ledger, :read)
      refute Rows.explicit_reads?()

      made = explicit_without_marker!(u, v, "Made")
      %{id: old} = Engram.Fixtures.insert_marker!(u, v, "Old/Empty", flagged: false)
      flagged = put_flagged_over_marker!(u, v, "Both")

      assert {:ok, ["Both", "Made", "Old/Empty"]} = Notes.list_explicit_folders(u, v)
      # One listed twice by its marker and its row goes by the row's id.
      assert payload_ids(u, v) == %{"Made" => made, "Old/Empty" => old, "Both" => flagged}
      assert {:ok, ["Old/Empty"]} = Notes.resolve_folder_markers(u, v, [old])

      assert {:ok, _, listing} = Handlers.handle("list_folder", u, v, %{"folder" => "Old"})
      assert inspect(listing) =~ "Old/Empty"

      # The ledger's pass flags it; the flag alone then lists it.
      FolderTable.run_pass(user_ids: [u.id])
      Engram.ServiceConfig.put_override(:explicit_folders_ledger, :done)
      assert {:ok, ["Both", "Made", "Old/Empty"]} = Notes.list_explicit_folders(u, v)
    end

    test "an open ledger: an old unflagged marker's folder can be deleted", ctx do
      %{user: u, vault: v} = ctx
      Engram.ServiceConfig.put_override(:explicit_folders_ledger, :read)
      Engram.Fixtures.insert_marker!(u, v, "Old", flagged: false)

      assert {:ok, ["Old"]} = Notes.list_explicit_folders(u, v)
      assert {:ok, :deleted} = Notes.delete_folder_marker(u, v, "Old")
      assert {:ok, []} = Notes.list_explicit_folders(u, v)
    end

    # A marker made after its folder's row: each keeps its own id.
    defp put_flagged_over_marker!(u, v, folder) do
      id = explicit_without_marker!(u, v, folder)
      %{id: marker} = Engram.Fixtures.insert_marker!(u, v, folder)
      assert marker != id
      id
    end
  end

  # The listing's new statement as the app role, under RLS: the partial
  # index, never a read of the vault's or the tenant's folders. At the
  # 40-tenant shape (`QueryPlan.folders_tenant_shape!/2`) the policy's tenant is costed as an
  # average tenant, and with no bound `user_id` the custom plan read
  # `folders_user`, every folder of the tenant
  # (docs/context/notes-generic-plan-mis-pick.md, third instance).
  test "plan: the explicit read is the partial index under RLS", %{user: u, vault: v} do
    Engram.Fixtures.insert_notes!(u, v, for(i <- 1..400, do: %{path: "F#{i}/n.md"}))
    {:ok, _} = Notes.create_folder_markers(u, v, ["E1", "E2"])

    assert_vault_bound_plans!(u, fn -> Notes.list_explicit_folders(u, v) end, fn s ->
      s =~ ~r/FROM "folders".*"explicit"/s
    end)
  end

  # The whole-vault folder read of the manifest (`Rows.live_rows/2`) under
  # RLS: one vault's folders, never
  # `folders_user`. Bound to the vault alone they read it here. Their generic
  # plan still does, so they run unnamed and only ever get the custom plan.
  # Other tenants hold rows, as in prod: with one tenant in the table every
  # index covers it all, and the choice turns on cost ties.
  test "plan: the whole-vault folder read is bound to the vault", %{user: u, vault: v} do
    ensure_folders!(u, v, 400)
    ensure_folders!(u, insert(:vault, user: u), 1000)

    for _ <- 1..39 do
      {:ok, other} = Engram.Crypto.ensure_user_dek(insert(:user))
      ensure_folders!(other, insert(:vault, user: other), 40)
    end

    QueryPlan.fresh!("folders")
    me = self()
    pick = &(&1 =~ ~r/FROM "folders"/)

    for {users, vaults} <- [{-1, 40}, {40, 40}] do
      QueryPlan.folders_tenant_shape!(users, vaults)
      fun = fn -> Repo.with_tenant!(u.id, fn -> Rows.live_rows(u.id, v.id) end) end
      {_, queries} = QueryRecorder.record(fun)
      [{sql, params}] = for %{sql: s, params: p, pid: ^me} <- queries, pick.(s), do: {s, p}
      %{custom: custom} = QueryPlan.rls_plans(u.id, sql, params)
      QueryPlan.assert_scans_vault_bound!(custom, fn -> plan_diagnostics(u, sql, params) end)
      assert_never_named!(fun, pick)
    end
  end

  defp ensure_folders!(user, vault, n) do
    paths = for i <- 1..n, do: "F#{i}"
    {:ok, _} = Repo.with_tenant!(user.id, fn -> Rows.ensure_all(user, vault.id, paths) end)
  end

  # The names of a whole vault's rows are not opened to place no folder.
  test "chain_paths/3 of no ids opens no row", %{user: u} do
    {:ok, dek} = Engram.Crypto.get_dek(u)
    assert Rows.chain_paths(dek, [:unopened], []) == %{}
  end

  # The explicit read (the statement of `fun` that `pick` matches) is bound
  # to the vault in its custom AND its forced generic plan, at the 40-tenant
  # statistics shape, at one where every tenant looks unique, and with dead
  # explicit entries in the partial index (a probe: a partial index holding
  # dead entries is costed as a read of all its pages, and with only
  # `folders_explicit_vault_live` the planner read `folders_user`, every
  # folder of the tenant: #2639's CI). With `folders_explicit_user_vault`
  # it reads one vault. `scope` picks the part of the plan to check (the
  # counts statement's explicit leg).
  #
  # Pinned (#2678): `folders` is rewritten and analyzed from this test's rows
  # alone first (`QueryPlan.fresh!/1`), so dead rows an earlier test in the
  # partition left (a rolled-back insert keeps its pages) cannot decide the
  # plan; the dead-entries shape adds its own.
  defp assert_vault_bound_plans!(user, fun, pick) do
    me = self()
    other_vault_folders!(user)
    QueryPlan.fresh!("folders")

    for {users, vaults, dead} <- [{40, 40, 0}, {-1, 40, 0}, {40, 40, 1500}] do
      if dead > 0, do: QueryPlan.dead_explicit_folders!(dead)
      QueryPlan.folders_tenant_shape!(users, vaults)
      {_, queries} = QueryRecorder.record(fun)
      [{sql, params}] = for %{sql: s, params: p, pid: ^me} <- queries, pick.(s), do: {s, p}
      %{custom: custom, generic: generic} = QueryPlan.rls_plans(user.id, sql, params)

      for {kind, plan} <- [custom: custom, generic: generic] do
        QueryPlan.assert_scans_vault_bound!(plan, fn ->
          "#{kind} plan, n_distinct #{users}/#{vaults}, #{dead} dead rows\n" <>
            plan_diagnostics(user, sql, params)
        end)
      end
    end

    assert_never_named!(fun, pick)
  end

  # A second vault of the tenant holding folder rows. With one vault, a
  # `folders_user` read IS the vault's folders and costs the same as a
  # vault-keyed one, so the check could not tell a tenant-wide plan from a
  # vault-bound one; with these, a tenant-wide read visibly crosses vaults.
  defp other_vault_folders!(user) do
    other = insert(:vault, user: user)

    for chunk <- Enum.chunk_every(1..250, 50),
        do: {:ok, _} = Notes.create_folder_markers(user, other, Enum.map(chunk, &"X#{&1}"))

    %{rows: [[n]]} =
      Repo.query!("SELECT count(*) FROM folders WHERE vault_id = $1 AND deleted_at IS NULL", [
        Ecto.UUID.dump!(other.id)
      ])

    assert n >= 200, "precondition: the other vault holds #{n} folder rows"
  end

  # On a failing plan test: the plan with cost estimates, and the statistics
  # the planner costed it from (pg_class sizes of folders and its indexes,
  # pg_stats of the key columns), so a CI-only red reads from the log.
  defp plan_diagnostics(user, sql, params) do
    %{custom: costed} = QueryPlan.rls_plans(user.id, sql, params, costs: true)

    sizes =
      Repo.query!(
        "SELECT c.relname, c.relpages, c.reltuples::bigint FROM pg_class c " <>
          "WHERE c.relname = 'folders' OR c.oid IN " <>
          "(SELECT indexrelid FROM pg_index WHERE indrelid = 'folders'::regclass) ORDER BY 1"
      ).rows

    stats =
      Repo.query!(
        "SELECT attname, n_distinct, null_frac, " <>
          "(SELECT array_agg(round(f::numeric, 4)) FROM unnest(most_common_freqs[1:3]) f) " <>
          "FROM pg_stats WHERE tablename = 'folders' " <>
          "AND attname IN ('user_id', 'vault_id', 'explicit', 'deleted_at', 'parent_id')"
      ).rows

    "costed custom plan:\n#{costed}\nsizes #{inspect(sizes)}\npg_stats #{inspect(stats)}"
  end

  # Past the 5 custom plans a named statement gets before Postgres may switch
  # it to a generic one: each of 7 runs sends the statement, and none
  # prepares it by name (`prepare: :unnamed`), so it only ever runs on a
  # custom plan.
  defp assert_never_named!(fun, pick) do
    me = self()

    sqls =
      for _ <- 1..7 do
        {_, runs} = QueryRecorder.record(fun)
        [sql] = for %{sql: s, pid: ^me} <- runs, pick.(s), uniq: true, do: s
        sql
      end

    for sql <- Enum.uniq(sqls),
        do:
          assert(
            Repo.query!("SELECT 1 FROM pg_prepared_statements WHERE statement = $1", [sql]).rows ==
              [],
            "prepared by name:\n" <> sql
          )
  end

  # The #2639 review, H1: a row a pre-#2639 cascade left explicit with its
  # marker gone must not be listed, and a path delete must clear it.
  describe "stale explicit rows" do
    test "a path delete (DELETE /folders/<path>) clears a stale row", %{user: u, vault: v} do
      explicit_without_marker!(u, v, "Stale")

      assert {:ok, :deleted} = Notes.delete_folder_marker(u, v, "Stale")
      assert {:ok, []} = Notes.list_explicit_folders(u, v)
      assert {:ok, :not_found} = Notes.delete_folder_marker(u, v, "Stale")
    end

    # With the rollback floor above the marker stop's release (D, #2674),
    # only the FolderTable ledger gates (the reconcile is retired in release J).
    test "the gate waits for the FolderTable ledger", %{user: _u} do
      Engram.ServiceConfig.put_override(:explicit_folders_ledger, :read)
      Engram.DataCase.clear_request_caches()
      refute Rows.explicit_reads?()

      DataMigrations.mark_done(FolderTable.name(), FolderTable.version())
      Engram.DataCase.clear_request_caches()
      assert Rows.explicit_reads?()
    end
  end

  # The #2639 review, M1: the cascade's marker leg clears the flag even when
  # the folder row is kept (here: content, and no rows leg at all).
  @tag :mid_upgrade_shape
  test "a cascade that deletes a marker clears the flag on the row it keeps", ctx do
    %{user: u, vault: v} = ctx
    Engram.Fixtures.insert_markers!(u, v, ["K"])
    put_note(u, v, "K/n.md")
    {:ok, rows} = Notes.scan_folders(u, v, ["K"])
    marker_rows = Enum.filter(rows, &(&1.kind == "folder"))

    assert {:ok, %{deleted: 1}} = Notes.delete_scanned(u, v, marker_rows)
    assert {:ok, []} = Notes.list_explicit_folders(u, v)
    {:ok, counts} = Notes.list_folders_with_counts(u, v)
    assert %{"K" => 1} = Map.new(counts, &{&1.folder, &1.count})
  end

  # An explicit row stamped with the vault's seq as it was made, no marker. A
  # stamp above the vault's seq would read as made after the delete's plan,
  # and the delete keeps such a row.
  defp empty_folder_e_made!(user, vault, folder) do
    {:ok, _} = Notes.create_folder_markers(user, vault, [folder])
    Repo.query!("DELETE FROM notes WHERE vault_id = $1 AND kind = 'folder'", [dump(vault.id)])

    seq = Repo.with_tenant!(user.id, fn -> Engram.Vaults.raw_current_seq(vault.id) end)

    Repo.query!("UPDATE folders SET explicit_seq = $2 WHERE id = $1", [
      dump(row_id(user, folder)),
      seq
    ])
  end

  # E -> D rollback: an empty folder E made carries `explicit_seq` and no
  # marker. D deletes it, then undoes the delete: with no trashed marker to
  # bring the flag back, the trashed row must keep it.
  test "an undo in D brings back an empty folder E made (explicit_seq, no marker)", ctx do
    %{user: u, vault: v} = ctx
    empty_folder_e_made!(u, v, "E")
    assert {:ok, ["E"]} = Notes.list_explicit_folders(u, v)
    op = Ecto.UUID.generate()

    assert {:ok, _} = Engram.Folders.delete(u, v, "E", recursive: true, op_id: op)
    assert {:ok, []} = Notes.list_explicit_folders(u, v)
    assert {:ok, _} = Engram.Folders.restore_op(u, v, op)
    assert {:ok, ["E"]} = Notes.list_explicit_folders(u, v)
  end

  # The same E folder, but a note recreates its path before the undo: the
  # undo merges into the note's (non-explicit) row and must carry the flag
  # there, as a rename merge's `retire/2` does. Red without the restore's
  # merge carry: the folder drops from listings once the note goes.
  test "an undo merged into a note's row keeps an empty folder E made", ctx do
    %{user: u, vault: v} = ctx
    empty_folder_e_made!(u, v, "E")
    op = Ecto.UUID.generate()

    assert {:ok, _} = Engram.Folders.delete(u, v, "E", recursive: true, op_id: op)
    assert {:ok, []} = Notes.list_explicit_folders(u, v)
    {:ok, _} = Notes.upsert_note(u, v, %{"path" => "E/n.md", "content" => "x"}, actor: "api")
    assert {:ok, _} = Engram.Folders.restore_op(u, v, op)
    :ok = Notes.delete_note(u, v, "E/n.md")

    assert {:ok, ["E"]} = Notes.list_explicit_folders(u, v)
  end

  # The rows leg alone (no marker left to clear the flag first, as a
  # cascade's marker leg does). D cleared a D-era row's flag here; from E on
  # every trashed row keeps it (an undo has no marker to re-create it from),
  # and listings read live rows only.
  test "a trashed row keeps its flag, D-era (explicit_seq NULL) too", ctx do
    %{user: u, vault: v} = ctx
    {:ok, _} = Notes.create_folder_markers(u, v, ["D"])
    Repo.query!("DELETE FROM notes WHERE vault_id = $1 AND kind = 'folder'", [dump(v.id)])
    id = row_id(u, "D")
    # D-era: no stamp (J's marker writes stamp 0).
    Repo.query!("UPDATE folders SET explicit_seq = NULL WHERE id = $1", [dump(id)])

    assert 1 =
             Repo.with_tenant!(u.id, fn ->
               Rows.soft_delete(u, v.id, ["D"], Ecto.UUID.generate())
             end)

    assert %{rows: [[true, nil, true]]} =
             Repo.query!(
               "SELECT explicit, explicit_seq, deleted_at IS NOT NULL FROM folders WHERE id = $1",
               [dump(id)]
             )
  end

  defp row_id(user, path), do: FolderRows.tree(user)[path].id
  defp dump(id), do: Ecto.UUID.dump!(id)

  # The explicit flag comes with the folder rows (leg 5): a leg of its own read
  # every explicit folder a second time (56,000 rows a listing, prod 2026-12-23).
  test "the counts read the vault's folders once", %{user: u, vault: v} do
    {:ok, _} = Notes.create_folder_markers(u, v, ["E1", "E2"])

    {_, queries} =
      QueryRecorder.record(fn ->
        Repo.with_tenant!(u.id, fn -> Notes.raw_folder_count_rows(u, v) end)
      end)

    assert [one] = QueryPlan.reading(queries, "folders")
    assert length(Regex.scan(~r/FROM "folders"/, one)) == 1
  end

  # The counts' folder-rows leg (leg 5, every folder row of the vault) as the
  # app role, at the 40-tenant shape, for a user with a second, bigger vault.
  # With only the policy's tenant it read `folders_user`: every folder of
  # every vault of the user. Each folder scan must lead with `vault_id`. Its
  # generic plan still reads `folders_user` (a bound tenant is costed as an
  # average one), so the statement runs unnamed: the custom plan is the
  # only one it gets, and it never runs on a generic plan.
  # KNOWN GAP, pre-existing on main: the counts' folder-rows leg (leg 5,
  # every folder row of the vault, explicit or not, live or not) has no
  # explicit predicate for a partial index to match, so its only
  # tenant-and-vault path is a full index, and a full `(user_id, vault_id)`
  # index breaks the folder walk (`WalkIndexCondTest`). With `folders_user
  # (user_id)` present the planner can read every folder of the tenant for
  # it (a probe at 0 to 20,000 dead rows did). The fix is dropping
  # `folders_user`, a schema decision (follow-up to #2639). When it lands
  # this test fails: invert it into a strict `assert_vault_bound_plans!`
  # check on the leg.
  test "known gap: the counts' folder-rows leg can read folders_user (pre-existing on main)" do
    indexes =
      Repo.query!("SELECT indexname, indexdef FROM pg_indexes WHERE tablename = 'folders'").rows

    assert Enum.any?(indexes, fn [name, _] -> name == "folders_user" end),
           "folders_user is gone: the known gap is fixed, invert this test"

    refute Enum.any?(indexes, fn [_, defn] ->
             defn =~ ~r/\(user_id, vault_id[,)]/ and not (defn =~ " WHERE ")
           end),
           "a full (user_id, vault_id) index exists: check the walk and invert this test"
  end

  test "the folders scan check refuses tenant-wide, unconditioned and seq scans" do
    good = """
    ->  Index Only Scan using folders_explicit_vault_live on folders f0 (actual rows=2.00 loops=1)
          Index Cond: (vault_id = 'v'::uuid)
    ->  Bitmap Heap Scan on folders f0_1 (actual rows=40.00 loops=1)
          Recheck Cond: ((user_id = 'u'::uuid) AND (vault_id = 'v'::uuid))
          ->  Bitmap Index Scan on folders_explicit_user_vault (actual rows=40.00 loops=1)
                Index Cond: ((user_id = 'u'::uuid) AND (vault_id = 'v'::uuid))
    ->  Index Scan using folders_pkey on folders f1
          Index Cond: (id = ANY ((InitPlan 2).col1))
    """

    QueryPlan.assert_scans_vault_bound!(good)

    for bad <- [
          # the tenant's whole folder index
          "->  Index Scan using folders_user on folders f2 (actual rows=2.00 loops=1)\n" <>
            "      Index Cond: (user_id = 'u'::uuid)\n",
          # folders_user as one arm of a BitmapAnd whose other arm is vault-bound
          "->  Bitmap Heap Scan on folders f2 (actual rows=2.00 loops=1)\n" <>
            "      Recheck Cond: ((vault_id = 'v'::uuid) AND (user_id = 'u'::uuid))\n" <>
            "      ->  BitmapAnd\n" <>
            "            ->  Bitmap Index Scan on folders_parent_all_ids\n" <>
            "                  Index Cond: (vault_id = 'v'::uuid)\n" <>
            "            ->  Bitmap Index Scan on folders_user\n" <>
            "                  Index Cond: (user_id = 'u'::uuid)\n",
          # a bitmap arm on another index with no vault condition
          "->  Bitmap Heap Scan on folders f2 (actual rows=2.00 loops=1)\n" <>
            "      Recheck Cond: (parent_id = 'p'::uuid)\n" <>
            "      ->  Bitmap Index Scan on folders_parent_name_keys\n" <>
            "            Index Cond: (parent_id = 'p'::uuid)\n",
          # a full index scan, no condition at all
          "->  Index Scan using folders_pkey on folders f2 (actual rows=2.00 loops=1)\n" <>
            "      Filter: (vault_id = 'v'::uuid)\n",
          # a primary-key probe that also reads by another key
          "->  Index Scan using folders_pkey on folders f2 (actual rows=2.00 loops=1)\n" <>
            "      Index Cond: ((id = 'i'::uuid) AND (parent_id = 'p'::uuid))\n",
          # a seq scan
          "->  Seq Scan on folders f2 (actual rows=2.00 loops=1)\n" <>
            "      Filter: (vault_id = 'v'::uuid)\n"
        ] do
      assert_raise ExUnit.AssertionError, fn ->
        QueryPlan.assert_scans_vault_bound!(good <> bad)
      end
    end
  end

  # A batch move whose target is a folder ROW id (what the listings hand out
  # since the flag reads) with no marker behind it.
  test "batch_move_notes into an explicit folder given by its row id", %{user: u, vault: v} do
    explicit_without_marker!(u, v, "Target")
    row_id = FolderRows.tree(u)["Target"].id
    note = put_note(u, v, "n.md")

    assert {:ok, %{moved: 1}} = Notes.batch_move_notes(u, v, [note.id], row_id)
    assert {:ok, %{path: "Target/n.md"}} = Notes.get_note(u, v, "Target/n.md")
  end

  # The #2649 review, H1: an empty explicit folder with no marker is a bare
  # folder row; every rename and move surface must move it.
  describe "renaming an empty explicit folder with no marker" do
    test "Folders.rename moves it and reports the folder", %{user: u, vault: v} do
      explicit_without_marker!(u, v, "Empty")

      assert {:ok, %{notes: 0, attachments: 0, folders: 1}} =
               Engram.Folders.rename(u, v, "Empty", "Renamed")

      assert {:ok, ["Renamed"]} = Notes.list_explicit_folders(u, v)
    end

    test "MCP rename_folder moves it", %{user: u, vault: v} do
      explicit_without_marker!(u, v, "Empty")

      assert {:ok, _, _} =
               Engram.MCP.Handlers.handle("rename_folder", u, v, %{
                 "old_folder" => "Empty",
                 "new_folder" => "R2"
               })

      assert {:ok, ["R2"]} = Notes.list_explicit_folders(u, v)
    end

    test "a batch move by id moves it", %{user: u, vault: v} do
      id = explicit_without_marker!(u, v, "Empty")
      {:ok, %{folders: [%{id: _}]}} = Notes.create_folder_markers(u, v, ["Into"])

      assert {:ok, _} = Engram.Folders.batch_move(u, v, [id], {:path, "Into"})
      assert {:ok, ["Into", "Into/Empty"]} = Notes.list_explicit_folders(u, v)
    end

    test "control: a bare derived row is still not found over REST/MCP", %{user: u, vault: v} do
      n = put_note(u, v, "D/n.md")
      :ok = Notes.delete_note(u, v, n.path)

      assert {:ok, %{notes: 0, attachments: 0, folders: 0}} =
               Engram.Folders.rename(u, v, "D", "E")

      assert {:error, {:folder_not_found, _}} =
               Engram.MCP.Handlers.handle("rename_folder", u, v, %{
                 "old_folder" => "D",
                 "new_folder" => "E"
               })
    end

    # The #2639 review: an explicit folder of attachments only (images) moves,
    # and the attachments with it; the bare recheck counts notes only.
    test "an explicit folder holding only attachments moves with them", %{user: u, vault: v} do
      explicit_without_marker!(u, v, "Pics")

      {:ok, _} =
        Engram.Attachments.upsert_attachment(u, v, %{
          "path" => "Pics/a.png",
          "content_base64" => Base.encode64("png")
        })

      assert {:ok, %{notes: 0, attachments: 1, folders: 1}} =
               Engram.Folders.rename(u, v, "Pics", "Photos")

      assert {:ok, ["Photos"]} = Notes.list_explicit_folders(u, v)
      {:ok, metas} = Engram.Attachments.list_attachments(u, v)
      assert Enum.map(metas, & &1.path) == ["Photos/a.png"]
    end

    # The #2639 review: content written under the folder after the rename's
    # scan, before its lock. The move sees it under the vault lock and asks
    # for a re-plan, so the note is cascaded, never left at the old path.
    test "a note that lands after the scan is cascaded, not left behind", %{user: u, vault: v} do
      explicit_without_marker!(u, v, "Late")
      put_note(u, v, "Late/n.md")

      assert {:error, :claims_stale} =
               Repo.with_tenant!(u.id, fn ->
                 Rows.move_bare_explicit(u, v.id, "Late", "Moved")
               end)

      assert {:ok, %{notes: 1, folders: 0}} = Engram.Folders.rename(u, v, "Late", "Moved")
      assert {:ok, _} = Notes.get_note(u, v, "Moved/n.md")
    end
  end
end
