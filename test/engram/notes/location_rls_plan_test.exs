defmodule Engram.Notes.LocationRlsPlanTest do
  # The S3 reads (Engram#2523) planned as prod runs them: as `engram_app`
  # with the tenant set, so FORCE RLS applies, in a custom AND a forced
  # generic plan (`QueryPlan.rls_plans/3`). Staging 2026-11-13: the by-path
  # lookup's `path_id = $ OR <name key>` qual applied `byteacat` and
  # `uuid_send` to columns, neither leakproof, so under RLS no part of it
  # could drive an index and every lookup read the tenant's whole vault on
  # `notes_user_vault_live` (1,341 buffers on 1,530 notes against 4 on
  # 0.83.0). `LocationPlanTest` reads plans as the suite's superuser, which
  # skips RLS, so it never saw it. See
  # docs/context/rls-leakproof-index-quals.md.
  #
  # Each test records the statements the real call sends and plans every
  # one that reads `notes` or `folders`: none may scan a vault's notes
  # (`notes_user_vault_live`, a Seq Scan), and the by-path lookup in a vault
  # with no moved folder reads `notes_path_live` within 0.83.0's buffers.
  #
  # 1,000 seeded notes, with `n_distinct = 40` on the tenant columns so a
  # generic `vault_id = $n` is costed as prod's (notes_generic_plan_mis_pick).
  # Not async: ALTER TABLE and the role drop.
  use Engram.DataCase, async: false

  setup {Engram.Fixtures, :mid_upgrade_shape}

  alias Engram.{Crypto, DataMigrations, Notes}
  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Repo

  setup do
    on_exit(fn ->
      Engram.Cache.clear_local(:note_split)
      DataMigrations.reset_cache()
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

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

    # The real notes after the seeded ones, so a feed page from `after`
    # reads only notes that decrypt.
    %{rows: [[after_seq]]} =
      Repo.query!("SELECT max(seq) FROM notes WHERE vault_id = $1", [Ecto.UUID.dump!(vault.id)])

    for path <- ["A/B/x.md", "A/B/y.md", "top.md"] do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => path, "content" => "# #{path}\n\nbody"},
          actor: "api"
        )
    end

    # Siblings at every level, so a probe by parent alone reads many rows
    # and the planner weighs the name (as LocationPlanTest does).
    {:ok, _} =
      Engram.Folders.create_markers(
        user,
        vault,
        for(i <- 1..60, do: "R#{i}") ++ for(i <- 1..60, do: "A/S#{i}")
      )

    # Every note keyed, as S5 leaves a vault before its first move without
    # a cascade (the only state the name probe runs in). CI seed 805596 read
    # the whole vault for the name probe (1,124 rows removed by filter) when
    # two causes met. Only ~3 of 1,003 rows were keyed, so `name_key` looked
    # no more selective than the tenant columns. And the `n_distinct = 40`
    # override below makes the planner expect about 1 row from
    # `notes_user_vault_live` and `notes_recent_index` (both led by
    # `user_id, vault_id`), so they tied with `notes_name_key_live` on rows
    # (`user_id` and the probe's `name_key` are InitPlan params it cannot
    # estimate). Pages per live tuple broke the tie, and dead entries
    # earlier tests left in the partition decided it. A random key per row
    # cannot match a probe.
    Repo.query!(
      "UPDATE notes SET name_key = sha512(id::text::bytea) " <>
        "WHERE vault_id = $1 AND name_key IS NULL AND kind = 'note'",
      [Ecto.UUID.dump!(vault.id)]
    )

    Repo.query!("ALTER TABLE notes ALTER COLUMN user_id SET (n_distinct = 40)")
    Repo.query!("ALTER TABLE notes ALTER COLUMN vault_id SET (n_distinct = 40)")
    # Rewritten, then ANALYZEd: the plan sees this test's rows only, not
    # the dead entries above or any earlier test's (`QueryPlan.fresh!/1`).
    QueryPlan.fresh!("notes")
    QueryPlan.fresh!("folders")

    :ok = DataMigrations.mark_done("note_split", 1)
    Engram.Cache.clear_local(:note_split)
    assert Notes.Keys.ids?()
    assert Notes.Location.on?()

    %{user: user, vault: vault, after_seq: after_seq}
  end

  # The vault holds a folder renamed without a cascade (an empty marker, so
  # no note's chain changes): the S5 write shape.
  defp mark_moved!(user, vault) do
    {:ok, _} = Engram.Folders.create_markers(user, vault, ["Moved"])

    Repo.query!(
      "UPDATE folders SET notes_cascaded = false WHERE vault_id = $1 AND parent_id IS NULL",
      [Ecto.UUID.dump!(vault.id)]
    )
  end

  # `%{sql => plans}` for every read of `notes` or `folders` `fun` sends,
  # after running it 7 times on this connection (past the 5 custom plans
  # Postgres tries before it may switch a named statement to a generic
  # one). `plans.custom` is always read; `plans.generic` only for a
  # statement Postgrex prepared NAMED, the only kind that can go generic: a
  # keyed `notes` lookup runs unnamed (`Keys.lookup?/1`), so its generic
  # plan is never run (0.83.0's own path lookup reads the whole vault on a
  # forced generic plan here, which is why it is unnamed;
  # notes-generic-plan-mis-pick.md). That it stays unnamed is asserted too.
  defp plans(user, fun) do
    Repo.query!("DISCARD PLANS")
    {_, queries} = QueryRecorder.record(fn -> for _ <- 1..7, do: fun.() end)
    me = self()

    reads =
      for %{sql: sql, params: params, pid: ^me} <- queries,
          sql =~ ~r/^\s*(WITH|SELECT)/i,
          sql =~ ~r/FROM "?(notes|folders)"?/,
          into: %{},
          do: {sql, params}

    assert reads != %{}, "no read of notes or folders recorded"

    %{rows: named} =
      Repo.query!("SELECT statement FROM pg_prepared_statements WHERE statement = ANY($1)", [
        Map.keys(reads)
      ])

    named = MapSet.new(List.flatten(named))

    Map.new(reads, fn {sql, params} ->
      plans = QueryPlan.rls_plans(user.id, sql, params)
      plans = if MapSet.member?(named, sql), do: plans, else: Map.delete(plans, :generic)
      {sql, plans}
    end)
  end

  @bad [
    "notes_user_vault_live",
    "Seq Scan on notes",
    "Seq Scan on folders",
    # A parent-only key (reads siblings); `folders_parent_name_ids` keys the name.
    ~r/folders_parent(?!_name_ids)/,
    "notes_recent_index"
  ]

  # Every custom plan; the generic plan of a statement S3 added or changed
  # (each carries the moved-folder probe on `notes_cascaded`: the by-path
  # name arm, a chain read, the feed's moved column). A named statement S3
  # left alone keeps 0.83.0's plan.
  defp refute_vault_scan!(plans) do
    for {sql, by_mode} <- plans,
        {mode, plan} <- by_mode,
        mode == :custom or sql =~ "notes_cascaded",
        bad <- @bad,
        do: refute(plan =~ bad, "#{mode} plan reads #{inspect(bad)}:\n#{sql}\n\n#{plan}")
  end

  defp lookup_plans(plans) do
    for {sql, p} <- plans, sql =~ ~s("path_id" = $), do: p
  end

  # 0.83.0's lookup reads the live path index once: 4 buffers on staging.
  @lookup_buffers 6

  describe "by-path lookup" do
    test "no moved folder: notes_path_live in 0.83.0's buffers, never generic", ctx do
      plans =
        plans(ctx.user, fn -> assert Notes.note_exists?(ctx.user, ctx.vault, "A/B/x.md") end)

      refute_vault_scan!(plans)

      # Unnamed, so never generic (a generic plan would read the vault).
      assert [%{custom: custom} = lookup] = lookup_plans(plans)
      refute Map.has_key?(lookup, :generic)
      assert custom =~ "notes_path_live", custom
      assert QueryPlan.buffers(custom) <= @lookup_buffers, custom

      # 0.83.0's statement: no walk, no name probe, no moved-folder probe
      # inside it (each costs planning on every unnamed call).
      refute custom =~ "folders", custom

      # The moved-folder probe is its own statement: one read of
      # `folders_moved_live` in the custom and the generic plan.
      assert [probe] = for({sql, p} <- plans, sql =~ "notes_cascaded", do: p)

      # Release M: plus the vault's first `notes_path_live` entry.
      for mode <- [:custom, :generic] do
        assert probe[mode] =~ "folders_moved_live", probe[mode]
        assert probe[mode] =~ "Index Scan Backward using notes_path_live", probe[mode]
        assert QueryPlan.buffers(probe[mode]) <= 5, probe[mode]
      end
    end

    test "a moved folder: name key and walk on their indexes, no vault scan", ctx do
      mark_moved!(ctx.user, ctx.vault)

      # An unheld path, so the walk and the name probe both run.
      plans =
        plans(ctx.user, fn -> refute Notes.note_exists?(ctx.user, ctx.vault, "A/B/new.md") end)

      refute_vault_scan!(plans)

      assert [%{custom: custom}] = lookup_plans(plans)

      for index <- [
            "notes_path_live",
            "folders_moved_live",
            "folders_live_name",
            "notes_name_key_live"
          ],
          do: assert(custom =~ index, "expected #{index}:\n#{custom}")

      # The moved arm adds the walk (one probe per segment, two here), the
      # holder probe and one name probe: measured 14-15 buffers, flat in the
      # vault's size.
      assert QueryPlan.buffers(custom) <= @lookup_buffers + 12, custom
    end

    # S5: a stored-path hit in a moved vault is checked for a moved chain
    # (`WalkSql.moved_chain/0`, a walk UP the row's `parent_id`s), so a note
    # whose folder moved without a cascade stops answering for its old path.
    # That walk runs for the matched row only, on a folders id key.
    # A claim or restore batch: one walk of the distinct folders and one
    # probe set on `notes_name_key_live`, never a per-path walk or a scan.
    test "a batch name check reads the name-key index", ctx do
      mark_moved!(ctx.user, ctx.vault)
      paths = for i <- 1..40, do: "A/B/n#{i}.md"

      plans =
        plans(ctx.user, fn -> Notes.Location.named_ids_at(ctx.user, ctx.vault.id, paths) end)

      refute_vault_scan!(plans)
      probe = for {sql, %{custom: c}} <- plans, sql =~ "name_key", do: c
      assert [custom] = probe
      assert custom =~ "notes_name_key_live", custom
    end

    # A deleted note's id asking for a path another live note holds: the
    # keyed-holder probe rides the moved-folder probe's statement and must
    # read `notes_path_live`, never the vault, and never go generic.
    test "a resurrect onto a held path probes notes_path_live, unnamed", ctx do
      {:ok, gone} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "gone.md", "content" => "g"},
          actor: "api"
        )

      :deleted = Notes.delete_note_reporting(ctx.user, ctx.vault, "gone.md")

      plans =
        plans(ctx.user, fn ->
          assert {:error, :path_taken, _} =
                   Notes.genesis_crdt_note(ctx.user, ctx.vault, gone.id, "top.md")
        end)

      assert [{_sql, probe}] = Enum.filter(plans, fn {sql, _} -> sql =~ "FROM (SELECT)" end)
      refute Map.has_key?(probe, :generic)
      assert probe.custom =~ "notes_path_live", probe.custom
      # The statement's other half: the moved-folder probe.
      assert probe.custom =~ "folders_moved_live", probe.custom
      refute_vault_scan!(%{"probe" => probe})

      # The keyless probe (`zk`) reads the vault's highest live `path_id`
      # backward on `notes_path_live`. `gone.md` was written and deleted
      # after `fresh!/1`, inside this test's open transaction, so its
      # entries stay in that index, dead to this snapshot and never killed.
      # When its random `path_id` is the vault's highest (about 1 run in
      # 1,000; CI measured 9 against 8, Engram#2793), the probe fetches its
      # heap page before reaching the live row: one buffer more, and only
      # then. Committed and pruned in prod, that entry is gone.
      %{rows: [[gone_on_top?]]} =
        Repo.query!(
          "SELECT NOT EXISTS (SELECT 1 FROM notes l WHERE l.vault_id = g.vault_id " <>
            "AND l.deleted_at IS NULL AND NOT l.is_folder AND l.path_id > g.path_id) " <>
            "FROM notes g WHERE g.id = $1",
          [Ecto.UUID.dump!(gone.id)]
        )

      bound = @lookup_buffers + 2 + if(gone_on_top?, do: 1, else: 0)
      assert QueryPlan.buffers(probe.custom) <= bound, probe.custom
    end

    test "a moved folder, a held path: the stale-holder check walks up on an id key",
         ctx do
      mark_moved!(ctx.user, ctx.vault)

      plans =
        plans(ctx.user, fn -> assert Notes.note_exists?(ctx.user, ctx.vault, "A/B/x.md") end)

      refute_vault_scan!(plans)
      assert [%{custom: custom}] = lookup_plans(plans)
      assert custom =~ "notes_path_live", custom
      # The walk up, one probe of a folder id key per level. Either unique
      # key on the folder id is fine (a planner tie seen on CI), never a scan.
      assert custom =~ ~r/folders_(pkey|vault_id_id_key)/, custom
      # Measured 35 (the name arm's walk and probe, the holder, and the walk
      # up a two-level chain for the matched row, the holder and the name
      # match), flat in the vault's size.
      assert QueryPlan.buffers(custom) <= @lookup_buffers + 29, custom
    end
  end

  # The other S3 reads that add a statement or a column (the feed page's
  # moved column, the chain reads of search, get-by-id and list_folder, and
  # get_notes), in both vault states.
  for moved? <- [false, true] do
    describe "S3 reads, moved folder #{moved?}" do
      setup ctx do
        if unquote(moved?), do: mark_moved!(ctx.user, ctx.vault)
        :ok
      end

      test "get_notes", ctx do
        plans =
          plans(ctx.user, fn ->
            Notes.get_notes_within(ctx.user, ctx.vault, ["A/B/x.md", "top.md"], 10_000_000)
          end)

        refute_vault_scan!(plans)

        # The moved arm's name probe plans on its index. Asserted by name,
        # not by buffers: both paths are held, so the probe never executes
        # and a vault-wide fallback (`notes_recent_index`, not in `@bad`)
        # would read no more buffers than the index does.
        if unquote(moved?) do
          probes = for {sql, %{custom: custom}} <- plans, sql =~ "name_key", do: custom
          assert probes != [], "no name probe recorded"
          for custom <- probes, do: assert(custom =~ "notes_name_key_live", custom)
        end
      end

      test "feed page", ctx do
        refute_vault_scan!(
          plans(ctx.user, fn ->
            {:ok, _} = Notes.list_changes_by_seq(ctx.user, ctx.vault, ctx.after_seq)
          end)
        )
      end

      test "get_note_by_id", ctx do
        {:ok, %{id: id}} = Notes.get_note(ctx.user, ctx.vault, "A/B/x.md")

        refute_vault_scan!(
          plans(ctx.user, fn -> {:ok, _} = Notes.get_note_by_id(ctx.user, ctx.vault, id) end)
        )
      end

      # Search's recent and filter modes and the MCP recent resource. The
      # page reads `notes_recent_index` by design (newest first, stops at the
      # limit), so it is checked apart from the chain read. The moved bit
      # rides the page; release M reads the page's chains in every vault.
      # `where:` (a filter's narrowing) keeps the page to the real notes; the
      # seeded ones do not decrypt.
      test "list_recent_notes", ctx do
        real = dynamic([n], n.seq > ^ctx.after_seq)

        plans =
          plans(ctx.user, fn ->
            {:ok, [_ | _]} = Notes.list_recent_notes(ctx.user, ctx.vault, 20, where: real)
          end)

        {page, rest} = Map.split_with(plans, fn {sql, _} -> sql =~ "title_ciphertext" end)
        assert [%{custom: custom}] = Map.values(page)
        assert custom =~ "notes_recent_index", custom
        refute_vault_scan!(rest)

        # Release M reads the page's chains in every vault.
        assert rest != %{}, "no chain read"
      end

      test "list_folder", ctx do
        refute_vault_scan!(
          plans(ctx.user, fn -> Notes.list_notes_in_folder_page(ctx.user, ctx.vault, "A/B") end)
        )
      end
    end
  end
end
