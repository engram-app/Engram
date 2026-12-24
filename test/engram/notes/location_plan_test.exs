defmodule Engram.Notes.LocationPlanTest do
  # Cost guard for the S3 by-path lookup (`Engram.Notes.Location`): one
  # statement, the live path index, and in a vault with a folder moved
  # without a cascade an index probe per path segment on `folders_live_name`
  # then `notes_name_key_live` for the name. Never a scan of the vault's
  # notes or of a folder's notes, whatever their count. Plans are read as
  # prod runs them, as `engram_app` with the tenant set
  # (`QueryPlan.rls_plans/3`): as the suite's superuser RLS is skipped, and
  # a qual it would keep from an index looks fine
  # (docs/context/rls-leakproof-index-quals.md).
  use Engram.DataCase, async: false

  setup {Engram.Fixtures, :mid_upgrade_shape}

  alias Engram.{Crypto, DataMigrations, Notes}
  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Repo

  setup do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    for i <- 1..40,
        do:
          {:ok, _} =
            Notes.upsert_note(user, vault, %{"path" => "A/B/n#{i}.md", "content" => "n"},
              actor: "api"
            )

    Engram.Fixtures.insert_built!(build_list(300, :note, user: user, vault: vault))

    # Siblings at every level, so a probe by parent alone reads many rows
    # and the planner weighs the name.
    {:ok, _} =
      Engram.Folders.create_markers(
        user,
        vault,
        for(i <- 1..60, do: "R#{i}") ++ for(i <- 1..60, do: "A/S#{i}")
      )

    # Statistics and layout from these rows only, as prod's are current:
    # dead keys earlier tests leave in `notes_name_key_live` flip the name
    # probe to `notes_user_vault_live` (LocationRlsPlanTest).
    QueryPlan.fresh!("notes")
    QueryPlan.fresh!("folders")

    on_exit(fn -> Engram.Cache.clear_local(:note_split) end)
    %{user: user, vault: vault}
  end

  defp mark_moved!(user, vault) do
    {:ok, _} = Engram.Folders.create_markers(user, vault, ["Moved"])

    Repo.query!("UPDATE folders SET notes_cascaded = false WHERE vault_id = $1", [
      Ecto.UUID.dump!(vault.id)
    ])
  end

  # The custom plan, under RLS, of the lookup `note_exists?/3` sends for
  # `path` (unheld, so in a moved vault the walk and the name probe run).
  defp lookup_plan(user, vault, path, exists?) do
    {_, queries} =
      QueryRecorder.record(fn -> assert Notes.note_exists?(user, vault, path) == exists? end)

    me = self()

    [%{sql: sql, params: params}] =
      for %{sql: sql, pid: ^me} = q <- queries,
          sql =~ "WITH RECURSIVE",
          sql =~ ~s(FROM "notes"),
          do: q

    QueryPlan.rls_plans(user.id, sql, params).custom
  end

  defp assert_plan(user, vault, path_index) do
    mark_moved!(user, vault)
    plan = lookup_plan(user, vault, "A/B/new.md", false)

    # Either name-key index (`notes_by_name_key_live` or `notes_name_key_live`).
    for index <- ["folders_moved_live", "name_key_live on notes", path_index],
        do: assert(plan =~ index, "expected #{index} in:\n#{plan}")

    # The walk's name-keyed probe: the live name index or the parent index
    # that keys the name (an unvacuumed table ties them, `WalkIndexCondTest`).
    assert plan =~ ~r/folders_(live_name|parent_name_ids)/, plan

    # No level reads a whole vault's (or a parent's) folders.
    refute plan =~ "Seq Scan", plan
    refute plan =~ "Hash Join", plan
    refute plan =~ ~r/folders_parent(?!_name_ids)/, plan
    refute plan =~ "notes_user_vault_live", plan
  end

  # Prod: the `note_split` ledger is done, so the path key is `path_id` on
  # `notes_path_live`.
  test "a by-path lookup reads the folder, name and live path-id indexes", ctx do
    :ok = DataMigrations.mark_done("note_split", 1)
    Engram.Cache.clear_local(:note_split)
    assert Engram.Notes.Keys.ids?()
    assert_plan(ctx.user, ctx.vault, "notes_path_live")
  end

  test "before the note_split ledger: the path_hmac index", ctx do
    Engram.Cache.clear_local(:note_split)
    refute Engram.Notes.Keys.ids?()
    assert_plan(ctx.user, ctx.vault, "notes_user_vault_path_v2")
  end

  # An unmoved vault does not send the walk at all (`Location.named?/2`
  # decides first: planning the arms on every unnamed lookup cost 7 ms as
  # `engram_app`); a moved one sends it and runs it. Run for real on the
  # statements the app sends, not inferred from the plan's shape.
  # The name arm's walk, not the S5 stale-holder check (its own recursive
  # CTE walks UP a matched row's chain, and runs only for such a row).
  defp walk_line(plan) do
    # The name arm's walk: the recursive union whose probe reads
    # a name-keyed index (`folders_live_name*` or `folders_parent_name_ids`;
    # the S5 stale-holder walk up reads an id key).
    lines = String.split(plan, "\n")

    lines
    |> Enum.with_index()
    |> Enum.filter(fn {l, _} -> l =~ "Recursive Union" end)
    |> Enum.find_value(fn {l, i} ->
      if lines
         |> Enum.slice(i, 12)
         |> Enum.any?(&(&1 =~ ~r/folders_(live_name|parent_name_ids)/)),
         do: l
    end) || flunk(plan)
  end

  test "an unmoved vault never sends the folder walk; a moved one runs it", ctx do
    {_, queries} =
      QueryRecorder.record(fn -> refute Notes.note_exists?(ctx.user, ctx.vault, "A/B/new.md") end)

    refute Enum.any?(queries, &(&1.sql =~ "WITH RECURSIVE"))

    mark_moved!(ctx.user, ctx.vault)
    refute walk_line(lookup_plan(ctx.user, ctx.vault, "A/B/new.md", false)) =~ "never executed"
  end

  # Release M: the moved-folder probe also asks whether the vault holds a
  # live note with no stored path key (release N's write shape), one probe
  # of `notes_path_live` by `(vault_id, path_id IS NULL)`, never a scan of
  # the vault's notes, custom plan or generic.
  test "the lookup probe reads notes_path_live for a note with no stored path", ctx do
    {_, queries} =
      QueryRecorder.record(fn ->
        refute Engram.Notes.Location.named?(ctx.user.id, ctx.vault.id)
      end)

    me = self()

    [%{sql: sql, params: params}] =
      for %{sql: sql, pid: ^me} = q <- queries, sql =~ "NULLS FIRST", do: q

    plans = QueryPlan.rls_plans(ctx.user.id, sql, params)

    for {kind, plan} <- [custom: plans.custom, generic: plans.generic] do
      assert plan =~ "notes_path_live", "#{kind}:\n#{plan}"
      assert plan =~ "folders_moved_live", "#{kind}:\n#{plan}"
      refute plan =~ "Seq Scan", "#{kind}:\n#{plan}"
      refute plan =~ "notes_user_vault_live", "#{kind}:\n#{plan}"
    end
  end
end
