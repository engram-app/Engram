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
  # Custom plans only. A generic plan of this union re-runs the per-key
  # minimum once per vault row (measured here: HMAC form 7,466 re-runs at
  # ~18.7k buffer hits each; ids form a hash join over all 3,734 live
  # notes), the mis-pick in docs/context/notes-generic-plan-mis-pick.md.
  # Only the `:unnamed` union, pinned by `TargetCandidatesPlanTest`, keeps
  # it out of reach: never drop that guard. Not async: ALTER TABLE.
  use Engram.DataCase, async: false

  alias Engram.DataMigrations
  alias Engram.Fixtures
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

    src = user |> Fixtures.insert_notes!(vault, Enum.map(paths, &%{path: &1})) |> List.last()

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
    %{user: user, vault: vault, src: src}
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

      %{custom: plan} = QueryPlan.rls_plans(user.id, union.sql, union.params)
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
      end
    end
  end
end
