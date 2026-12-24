defmodule Engram.NotesGenericPlanTest do
  # Guard: a lookup of `notes` by key never runs on a GENERIC plan.
  #
  # Postgrex prepares a named statement per query shape; from the 6th
  # execution Postgres may switch it to a generic plan, costed for an average
  # vault. Prod 2026-11-02 (engram_app, RLS set): the path lookup's generic
  # plan chose `notes_recent_index (user_id, vault_id, ...)` and filtered
  # `path_id` row by row over a 40k-note vault (12,665 buffers a call, 130k
  # calls in 5 days), while its custom plan read `notes_path_live` (3
  # buffers). `Engram.Notes.Keys.lookup?/1` + `Engram.Repo.prepare_query/3`
  # run every such lookup unnamed, so each call gets a custom plan.
  #
  # Each test runs the real call 7 times on the sandbox connection
  # (`QueryPlan.after_runs/3`, `no_generic: true`): no named statement with
  # its SQL may go generic, and its custom plan for the recorded values must
  # read the key index.
  #
  # The tenancy shape is set with `ALTER COLUMN ... SET (n_distinct = 40)`:
  # the planner sees 40 tenants, as prod sees hundreds, so a generic
  # `vault_id = $2` is a fraction of this vault (on main, this setup
  # reproduces the prod plan exactly). Not async: ALTER TABLE locks `notes`
  # until the sandbox rolls back.
  use Engram.DataCase, async: false

  alias Engram.DataMigrations
  alias Engram.Links
  alias Engram.Notes
  alias Engram.QueryPlan
  alias Engram.Repo

  setup do
    on_exit(fn ->
      Engram.Cache.clear_local(:note_split)
      DataMigrations.reset_cache()
    end)

    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Big", Ecto.UUID.generate())

    for path <- ["A.md", "F/one.md"] do
      {:ok, _} = Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")
    end

    seed_notes!(user, vault)
    :ok = Engram.Fixtures.key_notes!(vault)

    Repo.query!("ALTER TABLE notes ALTER COLUMN user_id SET (n_distinct = 40)")
    Repo.query!("ALTER TABLE notes ALTER COLUMN vault_id SET (n_distinct = 40)")
    Repo.query!("ANALYZE notes")

    :ok = DataMigrations.mark_done("note_split", 1)
    Engram.Cache.clear_local(:note_split)
    assert Notes.Keys.ids?()

    %{user: user, vault: vault}
  end

  # 1,000 notes of random keys, in one INSERT (`Fixtures.insert_notes!/3`).
  defp seed_notes!(user, vault) do
    Engram.Fixtures.insert_notes!(
      user,
      vault,
      for(
        _ <- 1..1000,
        do:
          build(:note,
            path_hmac: :crypto.strong_rand_bytes(32),
            folder_hmac: :crypto.strong_rand_bytes(32),
            basename_hmac: :crypto.strong_rand_bytes(32)
          )
      )
    )
  end

  # The custom plan of the statement `fun` sends, after 7 runs in which no
  # named statement with its SQL went generic.
  defp plan_of(fun, pattern),
    do: QueryPlan.after_runs(fun, pattern, no_generic: true).custom

  # A path is looked up by its folder row and name, whose key is the index's.
  for {what, read, pattern} <- [
        {"note_exists?/3 (note_by_path_query)",
         quote(do: fn u, v -> assert Notes.note_exists?(u, v, "A.md") end), "m\\.name_key = "},
        {"get_note/3 (the full read with the body join)",
         quote(do: fn u, v -> assert {:ok, _} = Notes.get_note(u, v, "A.md") end),
         "m\\.name_key = "},
        {"note_ids_for_paths/3",
         quote(do: fn u, v -> Notes.note_ids_for_paths(u, v, ["A.md"]) end), "name_key"}
      ] do
    test "#{what} reads the name key's index", %{user: u, vault: v} do
      plan = plan_of(fn -> unquote(read).(u, v) end, Regex.compile!(unquote(pattern)))
      assert plan =~ "notes_by_name_key_live", plan
    end
  end

  # A self-host before release P's drop: the stored path keys.
  describe "stored paths" do
    setup %{user: u, vault: v} do
      :ok = Engram.Fixtures.keyed_paths!()
      :ok = Notes.delete_note(u, v, "A.md")
      {:ok, _} = Notes.upsert_note(u, v, %{"path" => "K.md", "content" => "x"}, actor: "api")
      Repo.query!("ANALYZE notes")
      :ok
    end

    test "note_exists?/3 (note_by_path_query) reads notes_path_live", %{user: u, vault: v} do
      plan = plan_of(fn -> assert Notes.note_exists?(u, v, "K.md") end, ~r/"path_id" = \$/)
      assert plan =~ "notes_path_live", plan
    end

    test "get_note/3 (the full read with the body join) reads notes_path_live", ctx do
      %{user: u, vault: v} = ctx
      plan = plan_of(fn -> assert {:ok, _} = Notes.get_note(u, v, "K.md") end, ~r/"path_id" = \$/)
      assert plan =~ "notes_path_live", plan
    end

    test "note_ids_for_paths/3 reads notes_path_live", %{user: u, vault: v} do
      plan = plan_of(fn -> Notes.note_ids_for_paths(u, v, ["K.md"]) end, ~r/"path_id" = ANY/)
      assert plan =~ "notes_path_live", plan
    end
  end

  # R9.5 step 3: a folder listing places a note by `folder_ref_id`, so it
  # reads a reference index, not the folder key's `notes_folder`.
  test "a folder listing reads notes_folder_ref", %{user: u, vault: v} do
    plan =
      plan_of(
        fn -> {:ok, [_]} = Notes.list_notes_in_folder(u, v, "F") end,
        ~r/"folder_ref_id" = \$/
      )

    # Any index led by (vault_id, folder_ref_id), named exactly (S1 added
    # `notes_folder_ref_live_id`, release L the unique `notes_name_live`).
    assert plan =~ ~r/(using|Scan on) (notes_folder_ref(_live|_live_id)?|notes_name_live) /, plan
  end

  # Release O: link candidates are read by `basename_hmac` on a
  # `(user_id, vault_id, basename_hmac)` index, never by `basename_id` on
  # `notes_basename`, which release P drops with
  # `notes_user_id_vault_id_basename_hmac_path_length_index`. The union runs
  # unnamed (`Keys.lookup?/1`: `basename_hmac` is a key column), so no named
  # statement of it ever goes generic (7 runs, `no_generic`): forced generic,
  # as engram_app, it walks `notes_recent_index` (1,003 buffers here).
  #
  # Each custom plan below is prod's (engram_app, RLS). On release N's path
  # (names not the only address) the candidates are a few index pages; the
  # statement's `moved__` column still carries N's keyless probe there.
  # Names only, `WalkSql.named_probe/1` drops that probe, so the WHOLE
  # statement is bounded and flat from 20 notes to 2,000; after P's drops
  # only the kept `notes_user_id_vault_id_basename_hmac_index` serves it.
  @either_basename_index ~r/notes_user_id_vault_id_basename_hmac(_path_length)?_index/

  test "wikilink resolution reads a basename_hmac index unnamed, never notes_basename",
       %{user: u, vault: v} do
    :ok = Engram.Fixtures.keyed_paths!()
    refute Engram.Notes.Location.names_only?()
    plan = candidate_plan(u, v)
    assert candidate_buffers(plan, @either_basename_index) <= 4, "N\n#{plan}"

    :ok = Engram.KeylessNotes.install_shape!()
    :ok = Engram.Fixtures.name_live_index!()
    :ok = Engram.ServiceConfig.put_override(:path_write_gate, true)
    assert Engram.Notes.Location.names_only?()

    {:ok, small, _} = Engram.Vaults.register_vault(u, "Scale", Ecto.UUID.generate())

    {:ok, _} =
      Notes.upsert_note(u, small, %{"path" => "F/one.md", "content" => "x"}, actor: "api")

    grow!(u, small, 19)
    at_20 = bounded_plan!(u, small, @either_basename_index, "names only, 20 notes")
    grow!(u, small, 1980)
    at_2000 = bounded_plan!(u, small, @either_basename_index, "names only, 2,000 notes")
    assert at_2000 <= at_20 + 2, "not flat: #{at_20} at 20 notes, #{at_2000} at 2,000"

    for i <- ~w(notes_basename notes_user_id_vault_id_basename_hmac_path_length_index
               notes_path_live notes_user_vault_path_v2),
        do: Repo.query!("DROP INDEX IF EXISTS #{i}")

    bounded_plan!(
      u,
      small,
      ~r/notes_user_id_vault_id_basename_hmac_index/,
      "after P, 2,000 notes"
    )
  end

  defp grow!(u, vault, n) do
    seed =
      for _ <- 1..n,
          do:
            build(:note,
              path_hmac: :crypto.strong_rand_bytes(32),
              basename_hmac: :crypto.strong_rand_bytes(32)
            )

    Engram.Fixtures.insert_notes!(u, vault, seed)
    Repo.query!("ANALYZE notes")
  end

  # The custom plan (engram_app, RLS) of the candidate union resolving
  # "one" in `vault`, after 7 runs in which it never went generic.
  defp candidate_plan(u, vault) do
    resolve = fn -> assert {:note, _} = Links.resolve_target(u, vault, "one", "wikilink") end
    _ = QueryPlan.after_runs(resolve, ~r/"basename_hmac" = ANY/, no_generic: true)
    {_, queries} = Engram.QueryRecorder.record(resolve)

    assert [%{sql: sql, params: params}] =
             Enum.filter(queries, &(&1.sql =~ ~r/"basename_hmac" = ANY/))

    refute sql =~ "basename_id", sql
    %{custom: plan} = QueryPlan.rls_plans(u.id, sql, params)
    refute plan =~ "notes_basename", plan
    plan
  end

  # The whole statement bounded: the candidates in a few index pages, every
  # notes read keyed, at most 20 buffers. Returns the total.
  defp bounded_plan!(u, vault, index, what) do
    plan = candidate_plan(u, vault)
    diag = "#{what}\n#{plan}"
    assert candidate_buffers(plan, index) <= 4, diag
    QueryPlan.assert_notes_reads_bound!(plan, diag)
    refute plan =~ "zk", diag
    total = QueryPlan.buffers(plan)
    assert total <= 20, diag
    total
  end

  # The buffers of the plan's read of notes on an index matching `index`,
  # keyed by `basename_hmac` (fails when there is none).
  defp candidate_buffers(plan, index) do
    # Each plan node is its line up to the next `->`: an index scan of
    # `notes n0`, or the bitmap index scan under its heap scan.
    nodes =
      for node <- String.split(plan, ~r/\n(?=\s*->)/),
          [_, name] <-
            [Regex.run(~r/(?:Index (?:Only )?Scan using|Bitmap Index Scan on) (notes_\w+)/, node)],
          node =~ ~r/Index Cond: [^\n]*basename_hmac = ANY/,
          do: {name, node}

    assert match?([_], nodes), plan
    [{name, node}] = nodes
    assert name =~ index, plan
    [_, n] = Regex.run(~r/Buffers: shared hit=(\d+)/, node) || flunk("no buffers\n" <> plan)
    String.to_integer(n)
  end

  # A vault created after the last ANALYZE (a first sync) has no entry in the
  # most-common-values list, so even its custom plan estimates it at ~1 row,
  # and any vault-led index ties with the path index at one page (prod E1a: a
  # non-MCV vault's custom plan walked `notes_recent_index`). No index shape
  # breaks that tie; statistics do. 20261102120000 keeps 1,000 vaults in the
  # list. It also analyzed every 2% + 1,000 changed rows; 20261104120000
  # moved that to 5% + 1,000, because each ANALYZE at this target reads the
  # whole heap (prod: ~257 MB, ~8 times a day, a swap spike on the 4 GB
  # box). A first-sync vault over ~8k notes still gets same-day stats.
  # The settings asserts are what guard both choices. The plan half only shows the remedy (an analyzed
  # vault reads the name-key index); it passes on default statistics too, since
  # this DB has fewer than 100 vaults and any of them fits the list.
  test "notes keeps 1,000-entry stats and fast analyze; an analyzed new vault reads its name keys",
       %{user: u} do
    %{rows: [[target, user_target]]} =
      Repo.query!("""
      SELECT max(attstattarget) FILTER (WHERE attname = 'vault_id'),
             max(attstattarget) FILTER (WHERE attname = 'user_id')
      FROM pg_attribute WHERE attrelid = 'notes'::regclass
      """)

    assert {target, user_target} == {1000, 1000}

    %{rows: [[opts]]} =
      Repo.query!("SELECT reloptions FROM pg_class WHERE oid = 'notes'::regclass")

    assert "autovacuum_analyze_scale_factor=0.05" in opts
    assert "autovacuum_analyze_threshold=1000" in opts

    {:ok, fresh, _} = Engram.Vaults.register_vault(u, "Fresh", Ecto.UUID.generate())
    {:ok, _} = Notes.upsert_note(u, fresh, %{"path" => "A.md", "content" => "x"}, actor: "api")

    seed_notes!(u, fresh)
    :ok = Engram.Fixtures.key_notes!(fresh)

    Repo.query!("ANALYZE notes")
    plan = plan_of(fn -> assert Notes.note_exists?(u, fresh, "A.md") end, ~r/m\.name_key = /)
    assert plan =~ "notes_by_name_key_live", plan
  end

  # Prod 2026-12-22, a burst of creates: `put_frame_times/5` and a full note
  # read, each once per create, took about 7 ms a call (Engram#3170). Filtering
  # on the id AND the vault, they tied `notes_pkey` with every vault-led index
  # and walked the vault. The mode that goes wrong depends on the statistics:
  # the generic plan of an analyzed vault (`put_frame_times/5`), the CUSTOM
  # plan of a vault no ANALYZE has seen (both), so each statement is held to
  # the primary key in both modes and both shapes. As engram_app under RLS,
  # release P's indexes, no page all-visible.
  describe "a lookup by id reads notes_pkey, custom and generic" do
    setup %{user: u, vault: v} do
      :ok = Engram.KeylessNotes.install_shape!()
      :ok = Engram.Fixtures.name_live_index!()
      :ok = Engram.Fixtures.path_contract!()

      :ok = Engram.Fixtures.key_notes!(v)
      :ok = QueryPlan.fresh!("notes")

      {:ok, fresh, _} = Engram.Vaults.register_vault(u, "Fresh", Ecto.UUID.generate())
      seed_notes!(u, fresh)
      :ok = Engram.Fixtures.key_notes!(fresh)
      %{vaults: [analyzed: v, never_analyzed: fresh]}
    end

    test "put_frame_times/5", %{user: u, vaults: vaults} do
      for {shape, v} <- vaults do
        note = genesis!(u, v)
        now = System.os_time(:second)

        assert_pkey!(u, shape, ~r/^UPDATE "notes".*GREATEST/s, fn ->
          assert {:ok, 1} = Notes.put_frame_times(u, v, note.id, now - 60, now - 90)
        end)
      end
    end

    test "the re-read after a create's insert", %{user: u, vaults: vaults} do
      for {shape, v} <- vaults,
          do:
            assert_pkey!(u, shape, ~r/^SELECT n0\."id".*"content_nonce" = \$/s, fn ->
              genesis!(u, v)
            end)
    end

    # Names only: the note is found by the id its name key resolves to, so the
    # outer read is a lookup by id too. Before a create that id is NULL, and a
    # vault-led index still read every note to find nothing. Once per create,
    # so a first sync's reads grew with the square of the vault. Keyed, so it
    # always runs unnamed (`plan_of/2` fails if not) and only its custom plan
    # counts. The name key's own probe is held too: it only checks the vault, so
    # it cannot tie with a vault-led index either.
    test "the lookup by path, with and without a note there", %{user: u, vaults: vaults} do
      assert Notes.Location.names_only?()
      by_path = ~r/^SELECT .*FROM "notes" AS n0.*name_key/s

      for {shape, v} <- vaults do
        assert_pkey!(u, shape, by_path, fn -> genesis!(u, v) end, [:custom])

        # In the root, and in a folder with no row yet (walked in the statement).
        for path <- ["None.md", "No/Folder.md"] do
          missing = fn -> refute Notes.note_exists?(u, v, path) end
          plan_of(missing, by_path)
          assert_pkey!(u, shape, by_path, missing, [:custom])
        end
      end
    end

    test "every other read of one live note by id", %{user: u, vaults: vaults} do
      for {shape, v} <- vaults do
        %{id: id} = note = genesis!(u, v)
        by_id = ~r/^SELECT .*FROM "notes" AS n0.*n0\."id" = \$/s

        for read <- [
              fn -> assert Notes.note_in_vault?(u, v.id, id) end,
              fn -> assert Notes.live_id?(u, v, id) end,
              fn -> assert Notes.note_id_exists?(u, v, id) end,
              fn -> assert {:ok, _} = Notes.live_note_path(u, v, id) end,
              fn -> assert {:ok, _} = Notes.get_note_by_id(u, v, id) end,
              fn -> assert %{id: ^id} = Notes.change_by_id(u, v, id) end,
              fn -> assert {:ok, _, _} = Notes.authoritative_doc(u, note) end,
              fn -> assert :ok = Notes.delete_note_by_id(u, v, id) end
            ],
            do: assert_pkey!(u, shape, by_id, read)
      end
    end

    test "another vault's or user's note is not found by its id", %{user: u, vaults: vaults} do
      [analyzed: v, never_analyzed: other] = vaults
      id = genesis!(u, v).id
      now = System.os_time(:second)

      refute Notes.live_id?(u, other, id)
      refute Notes.live_id?(insert(:user), v, id)
      assert {:ok, 0} = Notes.put_frame_times(u, other, id, now, now)
      assert Notes.change_by_id(u, other, id) == nil
      assert Notes.change_by_id(insert(:user), v, id) == nil
    end

    test "a deleted note is out of scoped_live_id/3, and change_by_id/3 still serves it",
         %{user: u, vault: v} do
      id = genesis!(u, v).id
      :ok = Notes.delete_note_by_id(u, v, id)

      refute Notes.live_id?(u, v, id)
      assert %{id: ^id, deleted: true} = Notes.change_by_id(u, v, id)
    end

    # `(column = NULL) IS TRUE` is false, so a lost tenant would read as "not
    # found" (a delete answers that as done) where `==` raises.
    test "a nil user or vault raises instead of finding nothing", %{user: u, vault: v} do
      id = Ecto.UUID.generate()

      for {user, vault} <- [{u, nil}, {u, %{id: nil}}, {%{id: nil}, v}] do
        assert_raise FunctionClauseError, fn -> Notes.scoped_live_id(user, vault, id) end
      end
    end

    defp genesis!(u, v) do
      path = "New-#{System.unique_integer([:positive])}.md"
      {:ok, note} = Notes.genesis_crdt_note(u, v, Ecto.UUID.generate(), path)
      note
    end

    # The statements of `fun` matching `pattern`, as engram_app: the plans of
    # `modes` read the note (`n0`, `sn0` in a subquery) by its primary key alone. The
    # vault walk is over 100 buffers here; the largest right plan is 16.
    defp assert_pkey!(u, shape, pattern, fun, modes \\ [:custom, :generic]) do
      {_, queries} = Engram.QueryRecorder.record(fun)
      me = self()
      sent = Enum.filter(queries, &(&1.pid == me and &1.sql =~ pattern))
      assert sent != [], "#{shape}: no statement matched #{inspect(pattern)}"

      for %{sql: sql, params: params} <- sent,
          {mode, plan} <- QueryPlan.rls_plans(u.id, sql, params),
          mode in modes do
        diag = "#{shape} vault, #{mode} plan\n#{sql}\n#{plan}"

        scans =
          Regex.scan(~r/Scan (?:using (\S+) )?on notes s*n0 /, plan, capture: :all_but_first)

        assert Enum.uniq(scans) == [["notes_pkey"]], diag
        QueryPlan.assert_notes_reads_bound!(plan, diag)
        assert QueryPlan.buffers(plan) <= 40, diag
      end
    end
  end

  test "a whole-vault read stays a named (cached) statement" do
    # Only key lookups pay for a plan per call.
    refute Notes.Keys.lookup?(
             Ecto.Query.from(n in Notes.Note, where: n.vault_id == ^Ecto.UUID.generate())
           )

    assert Notes.Keys.lookup?(
             Ecto.Query.from(n in Notes.Note, where: n.path_id == ^Ecto.UUID.generate())
           )
  end
end
