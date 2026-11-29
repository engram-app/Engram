defmodule Engram.Links.ShortestCandidatePlanTest do
  # The `shortest` part of the link-target union (`Links.target_candidates/4`)
  # as prod runs it: `engram_app`, FORCE RLS, the tenant set, custom and
  # forced generic plans (`QueryPlan.rls_plans/3`).
  #
  # Its join back to the grouped minimum must read only the bare basename's
  # rows. Without a basename filter on the outer side, it read every live
  # note of the vault (a Hash Join over `notes_folder_ref`, 3,734 rows for a
  # one-row minimum), so a hub basename cost O(vault). Both forms: the ids
  # form (`note_split` done) and the HMAC form (notes before `note_split`,
  # attachments always). Not async: ALTER TABLE.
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

  # Rows every scan node on `notes` or `attachments` returned, over its loops.
  defp scan_rows(plan) do
    ~r/\bon (?:notes|attachments)\b(?!_)[^\n]*actual rows=([\d.]+) loops=(\d+)/
    |> Regex.scan(plan)
    |> Enum.map(fn [_, rows, loops] ->
      round(String.to_float(rows <> if(rows =~ ".", do: "", else: ".0"))) *
        String.to_integer(loops)
    end)
  end

  for ids? <- [true, false] do
    test "ids mode #{ids?}: a hub basename's shortest part reads its rows, not the vault's",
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

      %{custom: custom, generic: generic} =
        QueryPlan.rls_plans(user.id, union.sql, union.params)

      for {mode, plan} <- [custom: custom, generic: generic] do
        refute plan =~ "Seq Scan", "#{mode} plan:\n#{plan}"
        # The grouped minimum reads the hub's rows; every other read is a
        # probe. A read of the whole vault (3,734 notes, 3,733 attachments)
        # is the bug.
        assert Enum.max(scan_rows(plan)) <= @hub, "#{mode} plan:\n#{plan}"
      end
    end
  end
end
