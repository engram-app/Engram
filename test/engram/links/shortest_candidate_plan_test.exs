defmodule Engram.Links.ShortestCandidatePlanTest do
  # The `shortest` part of the link-target union (`Links.target_candidates/4`)
  # as prod runs it: `engram_app`, FORCE RLS, the tenant set, in a CUSTOM
  # plan (`QueryPlan.rls_plans/3`), on a 733-row hub basename in a vault of
  # 3,734 notes and 3,733 attachments.
  #
  # Rows read count what a scan returned plus what its filter removed, each
  # times loops: a 733-row read that filters down to one row is not a probe.
  #
  #   * join back: a probe on (basename, length), a few rows. Before, the
  #     ids form hashed every live note of the vault (3,734 rows through
  #     `notes_folder_ref`).
  #   * minimum: one index descent per key, a few rows, in both forms (ids:
  #     `notes_basename`; HMAC, notes before `note_split` and attachments
  #     always: the (basename_hmac, path_length) index). Before: a grouped
  #     read of all 733 same-name rows.
  #
  # The bounds are on CUSTOM plans. The forced GENERIC plan is the mis-pick
  # in docs/context/notes-generic-plan-mis-pick.md, pinned here as a
  # tripwire (`assert_generic_shortest_mis_pick!/3`): its join back walks
  # the vault on (user_id, vault_id), and in the HMAC form the per-key
  # minimum re-runs once per vault row. Prod never runs it: the union is
  # sent UNNAMED, so every call gets a custom plan. That guard is
  # `TargetCandidatesPlanTest` ("the union stays an unnamed statement",
  # both forms, with a positive control); this file also refutes a prepared
  # statement for the union it plans. Never drop that guard. Not async:
  # ALTER TABLE.
  use Engram.DataCase, async: false

  alias Engram.DataMigrations
  alias Engram.Fixtures
  alias Engram.Folders
  alias Engram.KeylessNotes
  alias Engram.Links
  alias Engram.Links.Parser
  alias Engram.Notes
  alias Engram.QueryPlan

  @union ~r/FROM "notes".*UNION ALL/s
  @hub 733
  @others 3_000

  setup do
    on_exit(fn ->
      Engram.Cache.clear_local(:note_split)
      DataMigrations.reset_cache()
    end)

    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)

    # One root `index.md` (the shortest), 732 more in folders, 3,000 others.
    paths =
      ["index.md"] ++
        for(i <- 2..@hub, do: "F#{i}/index.md") ++
        for(i <- 1..@others, do: "N#{i}.md") ++ ["zz/Source.md"]

    ids = Fixtures.insert_notes!(user, vault, Enum.map(paths, &%{path: &1}))
    {root, src} = {hd(ids), List.last(ids)}

    # The same shape in attachments (always the HMAC form): `img.png` x 733.
    (["img.png"] ++
       for(i <- 2..@hub, do: "F#{i}/img.png") ++ for(i <- 1..@others, do: "a#{i}.png"))
    |> Enum.chunk_every(500)
    |> Enum.each(&Fixtures.insert_attachments!(user, vault, Enum.map(&1, fn p -> %{path: p} end)))

    for table <- ~w(notes attachments),
        col <- ~w(user_id vault_id),
        do: Repo.query!("ALTER TABLE #{table} ALTER COLUMN #{col} SET (n_distinct = 40)")

    QueryPlan.fresh!("notes")
    QueryPlan.fresh!("attachments")
    %{user: user, vault: vault, src: src, root: root}
  end

  defp ids_mode(on?) do
    if on?, do: :ok = DataMigrations.mark_done("note_split", 1)
    Engram.Cache.clear_local(:note_split)
    assert Notes.Keys.ids?() == on?
  end

  @scan ~r/Scan(?: Backward)?(?: using (\w+))? on (notes|attachments) (\w+) \(actual rows=([\d.]+) loops=(\d+)\)/
  @removed ~r/Rows Removed by (?:Filter|Index Recheck): ([\d.]+)/

  # A few rows per probe; 733 is the hub.
  @probe 4

  # Every scan node on `notes` or `attachments` in `plan`: its table, alias,
  # rows read ((returned + removed by filter or recheck) x loops) and its own
  # Index Cond (a bitmap heap scan has none: its condition is a recheck).
  defp scans(plan) do
    plan
    |> String.split("\n")
    |> Enum.reduce([], fn line, acc ->
      case {Regex.run(@scan, line), acc} do
        {[_, _index, table, alias, rows, loops], _} ->
          [%{table: table, alias: alias, rows: num(rows), loops: num(loops), lines: []} | acc]

        {nil, [node | rest]} ->
          if line =~ ~r/->|^\s*(InitPlan|SubPlan)/,
            do: [Map.put(node, :done, true) | rest],
            else: [if(node[:done], do: node, else: %{node | lines: [line | node.lines]}) | rest]

        {nil, []} ->
          []
      end
    end)
    |> Enum.reverse()
    |> Enum.map(fn node ->
      own = Enum.join(node.lines, "\n")
      removed = Enum.sum(for [_, n] <- Regex.scan(@removed, own), do: num(n))

      cond =
        Enum.find_value(
          node.lines,
          "",
          &(Regex.run(~r/Index Cond: (.*)/, &1) |> then(fn m -> m && List.last(m) end))
        )

      %{
        table: node.table,
        alias: node.alias,
        text: own,
        read: round((node.rows + removed) * node.loops),
        cond: cond
      }
    end)
  end

  defp num(s), do: elem(Float.parse(s), 0)

  for ids? <- [true, false] do
    test "ids mode #{ids?}: the shortest part probes, it never reads the hub or the vault",
         %{user: user, vault: vault, src: src} do
      ids_mode(unquote(ids?))
      :ok = Links.replace_links(user, vault, src, Parser.extract("[[index]] [[img.png]]"))
      me = self()

      {links, queries} = Engram.QueryRecorder.record(fn -> Links.links_for_note(user, src) end)

      assert [
               %{target_path: "index.md", dangling: false},
               %{target_path: "img.png", dangling: false}
             ] = links

      union =
        Enum.find(queries, &(&1.pid == me and &1.sql =~ @union)) ||
          flunk("links_for_note/2 sent no candidate union")

      assert union.sql =~ "min(", union.sql

      # Sent unnamed (`TargetCandidatesPlanTest` holds the positive control).
      assert Repo.query!("SELECT 1 FROM pg_prepared_statements WHERE statement = $1", [
               union.sql
             ]).rows == []

      %{custom: plan, generic: generic} = QueryPlan.rls_plans(user.id, union.sql, union.params)
      refute plan =~ "Seq Scan", plan
      scans = scans(plan)

      for table <- ["notes", "attachments"] do
        # Ecto aliases a subquery's tables `s...`: the minimum's reads.
        {minimum, outer} =
          scans |> Enum.filter(&(&1.table == table)) |> Enum.split_with(&(&1.alias =~ ~r/^s/))

        # The join back (and the stale part, empty here): probes only, and
        # one of them on the length.
        for s <- outer,
            do: assert(s.read <= @probe, "#{table} #{s.alias} read #{s.read}:\n#{plan}")

        assert Enum.any?(outer, &(&1.cond =~ ~r/path_len(gth)? = /)),
               "#{table}: no join-back probe on the length:\n#{plan}"

        # Two bare keys (`index`, `img.png`), a descent each.
        read = minimum |> Enum.map(& &1.read) |> Enum.sum()
        assert minimum != [] and read <= 2 * @probe, "#{table} minimum read #{read}:\n#{plan}"

        ids_form? = unquote(ids?) and table == "notes"
        assert_generic_shortest_mis_pick!(generic, table, ids_form?)
      end
    end
  end

  # Tripwire for the shortest part's forced generic plan (the module header):
  # the join back walks every live row of the vault on (user_id, vault_id),
  # the basename only a row filter (measured 3,734 notes, 3,733 attachments);
  # the per-key minimum reads one row in the ids form and, in the HMAC
  # form, re-runs once per vault row (3,734 / 3,733). A change either way
  # (a regression or a bounded generic plan) fails here: update the pin.
  defp assert_generic_shortest_mis_pick!(plan, table, ids_form?) do
    vault_rows = if table == "notes", do: @hub + @others + 1, else: @hub + @others

    {minimum, outer} =
      plan
      |> scans()
      |> Enum.filter(&(&1.table == table))
      |> Enum.split_with(&(&1.alias =~ ~r/^s/))

    assert Enum.any?(outer, &(&1.read >= vault_rows and not (&1.cond =~ "basename"))),
           "#{table}: generic join back no longer walks the vault (update the pin):\n#{plan}"

    read = minimum |> Enum.map(& &1.read) |> Enum.sum()

    if ids_form?,
      do: assert(read <= 2 * @probe, "#{table}: generic ids minimum read #{read}:\n#{plan}"),
      else:
        assert(
          read >= vault_rows,
          "#{table}: generic minimum no longer re-runs per row:\n#{plan}"
        )
  end

  # Release M's `keyless` part (HMAC form, notes only) on release N's row
  # shape (`KeylessNotes.keyless!/1`: no stored path, no link keys,
  # `basename_hmac` kept). The vault: 10 keyless notes named `index`, 3 keyed
  # ones, a deleted `index` note, a folder-shaped row whose basename is
  # `index`, and keyless notes over many other names, 1,000 then 3,000. The
  # same name also lives keyless in another vault of this user and in
  # another tenant, so a missing tenant or vault bound, a deleted row or a
  # folder row would show up in the rows the part returns. `n_distinct = 40`
  # (module setup) is the 40-tenant shape of notes-generic-plan-mis-pick.md.
  describe "keyless part" do
    setup %{user: user} do
      :ok = KeylessNotes.install_shape!()
      ids_mode(false)
      vault = insert(:vault, user: user)

      keyless = for i <- 1..10, do: note!(user, vault, "K#{i}/index.md")
      Enum.each(keyless, &KeylessNotes.keyless!/1)
      keyed = for i <- 1..3, do: note!(user, vault, "Q#{i}/index.md")

      _ = note!(user, vault, "Del/index.md")
      :ok = Notes.delete_note(user, vault, "Del/index.md")

      # A folder-shaped row on the same basename with N's NULL keys
      # (`path_hmac`, `path_length`): only `kind = 'note'` keeps it out.
      folder = note!(user, vault, "Fold/index.md")

      Repo.query!(
        "UPDATE notes SET kind = 'folder', is_folder = true, path_hmac = NULL, path_length = NULL, " <>
          "title_ciphertext = NULL, tags_ciphertext = NULL WHERE id = $1",
        [Ecto.UUID.dump!(folder)]
      )

      other_vault = insert(:vault, user: user)
      {:ok, other_user} = Fixtures.user_with_dek_fixture()
      other_users_vault = insert(:vault, user: other_user)

      for {u, v} <- [{user, other_vault}, {other_user, other_users_vault}],
          i <- 1..3,
          do: KeylessNotes.keyless!(note!(u, v, "O#{i}/index.md"))

      src = note!(user, vault, "zz/Source.md")
      :ok = Links.replace_links(user, vault, src, Parser.extract("[[index]]"))
      %{vault: vault, src: src, keyless: keyless, keyed: keyed}
    end

    defp note!(user, vault, path) do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")

      note.id
    end

    # `n` more keyless notes, a name each, over 50 folders, in bulk (an
    # upsert each is minutes at this size). v5 asks a keyless note for a
    # folder row and a `name_hmac`, which the bulk fixture does not write, so
    # these rows get their folder's row and their path key's hash (never a
    # candidate: other basenames). Then N's shape, `KeylessNotes.keyless!/1`,
    # as for the `index` rows.
    defp add_keyless!(user, vault, from, n) do
      folders = for j <- 0..49, do: "D#{j}"

      {:ok, {:ok, refs}} =
        Repo.with_tenant(user.id, fn -> Folders.Rows.ensure_all(user, vault.id, folders) end)

      paths = for i <- from..(from + n - 1), do: {"D#{rem(i, 50)}", "D#{rem(i, 50)}/n#{i}.md"}
      ids = Fixtures.insert_notes!(user, vault, for({_, p} <- paths, do: %{path: p}))
      dump = &Ecto.UUID.dump!/1

      Repo.query!(
        "UPDATE notes n SET folder_ref_id = v.f, name_hmac = n.path_hmac " <>
          "FROM unnest($1::uuid[], $2::uuid[]) AS v(id, f) WHERE n.id = v.id",
        [Enum.map(ids, dump), Enum.map(paths, fn {f, _} -> dump.(refs[f]) end)]
      )

      Enum.each(ids, &KeylessNotes.keyless!/1)
      QueryPlan.fresh!("notes")
    end

    # The union, run as the tenant, and the keyless part's rows read and
    # returned in the custom and generic plans.
    defp keyless_reads(user, src) do
      me = self()
      {links, queries} = Engram.QueryRecorder.record(fn -> Links.links_for_note(user, src) end)
      assert [%{dangling: false}] = links

      union =
        Enum.find(queries, &(&1.pid == me and &1.sql =~ @union)) ||
          flunk("links_for_note/2 sent no candidate union")

      rows = Repo.with_tenant!(user.id, fn -> Repo.query!(union.sql, union.params).rows end)
      plans = QueryPlan.rls_plans(user.id, union.sql, union.params)

      parts =
        Map.new(plans, fn {mode, plan} ->
          part = keyless_part(plan)
          assert part != [], "#{mode}: no keyless part:\n#{plan}"
          {mode, {part |> Enum.map(& &1.read) |> Enum.sum(), plan}}
        end)

      {rows, parts}
    end

    test "all keyless: the basename's keyless rows, flat in vault size, right rows", ctx do
      %{user: user, vault: vault, src: src} = ctx
      add_keyless!(user, vault, 1, 1_000)
      {_, small} = keyless_reads(user, src)
      add_keyless!(user, vault, 1_001, 2_000)
      {rows, large} = keyless_reads(user, src)

      # The 10 keyless (keyless part) and the 3 keyed (shortest part, one
      # length); no deleted, folder, other-vault or other-tenant row.
      assert_union_rows!(rows, ctx.keyless ++ ctx.keyed)

      # Custom: the 10 `index` keyless rows plus a probe's slack, the same
      # at 1,000 and 3,000.
      {read, plan} = large.custom
      assert read <= 10 + @probe, "custom keyless part read #{read}:\n#{plan}"
      assert read == elem(small.custom, 0), "custom: #{elem(small.custom, 0)} at 1,000, #{read}"

      assert_generic_mis_pick!(large.generic)
    end
  end

  # The generic plan of the keyless part is the documented mis-pick
  # (docs/context/notes-generic-plan-mis-pick.md): a generic `= ANY($n)` is
  # costed as 10 descents, so a vault-led index wins and the basename is a
  # row filter, every keyless note of the vault read. Unreachable while the
  # union stays unnamed (`TargetCandidatesPlanTest`). Pinned so a fix that
  # bounds it shows up here.
  defp assert_generic_mis_pick!({read, plan}) do
    assert [node] = keyless_part(plan), "generic: not one keyless part node:\n#{plan}"
    refute node.cond =~ "basename_hmac", "generic keyless part now probes the basename:\n#{plan}"
    assert read > 10 + @probe, "generic keyless part read #{read}:\n#{plan}"
  end

  # The keyless part's scan: the only notes read naming `path_length IS
  # NULL` (Index Cond or Filter). The `moved__` gate's subplan (`z_...`) and
  # the minimum (`s...`) are not it; the gate also tests `path_hmac IS NULL`.
  defp keyless_part(plan) do
    plan
    |> scans()
    |> Enum.filter(
      &(&1.table == "notes" and &1.alias =~ ~r/^n/ and &1.text =~ "path_length IS NULL")
    )
  end

  # The union's rows are exactly `wanted` (note ids), each once, and
  # `moved__` (the vault's name-arms gate: it holds keyless notes) is true
  # on every row.
  defp assert_union_rows!(rows, wanted) do
    wanted = MapSet.new(wanted, &Ecto.UUID.dump!/1)
    got = for row <- rows, id <- row, MapSet.member?(wanted, id), do: id
    n = MapSet.size(wanted)
    assert length(rows) == n and length(got) == n and MapSet.new(got) == wanted, inspect(rows)

    assert Enum.all?(rows, fn row -> Enum.filter(row, &is_boolean/1) == [true] end),
           inspect(rows)
  end

  # A keyed hub (`index` x 733, module setup) plus keyless notes elsewhere:
  # the keyless part must read the 10 keyless `index` rows, not the hub's
  # keyed rows or the vault's keyless notes.
  test "keyed hub plus keyless notes: the keyless part reads only keyless index rows", ctx do
    %{user: user, vault: vault, src: src} = ctx
    :ok = KeylessNotes.install_shape!()
    ids_mode(false)
    keyless = for i <- 1..10, do: note!(user, vault, "KI#{i}/index.md")
    Enum.each(keyless, &KeylessNotes.keyless!/1)
    :ok = Links.replace_links(user, vault, src, Parser.extract("[[index]]"))

    add_keyless!(user, vault, 1, 1_000)
    {_, small} = keyless_reads(user, src)
    add_keyless!(user, vault, 1_001, 2_000)
    {rows, large} = keyless_reads(user, src)

    # The 10 keyless rows and the hub's shortest (root `index.md`), each once.
    assert_union_rows!(rows, keyless ++ [ctx.root])

    {read, plan} = large.custom
    assert read <= 10 + @probe, "custom keyless part read #{read}:\n#{plan}"
    assert read == elem(small.custom, 0), "custom: #{elem(small.custom, 0)} at 1,000, #{read}"
    assert_generic_mis_pick!(large.generic)
  end
end
