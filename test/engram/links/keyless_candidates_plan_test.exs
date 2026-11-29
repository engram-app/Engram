defmodule Engram.Links.KeylessCandidatesPlanTest do
  # Release M: the link-target union in prod's id form (`note_split` done)
  # sends no keyless part (a note with no stored path reads stale, so the
  # `stale` part returns it), and on a hub basename (733 `index.md`, the
  # 2026-10-18 shape) its plan, as `engram_app` under RLS, custom and
  # generic, reads no vault scan and costs the same in a vault five times
  # larger: O(1) in vault size. Not async: the ledger cache and statistics.
  use Engram.DataCase, async: false

  alias Engram.{DataMigrations, Fixtures, KeylessNotes, Links, QueryPlan}
  alias Engram.Links.Parser
  alias Engram.Repo

  @union ~r/FROM "notes".*UNION ALL/s

  setup do
    :ok = KeylessNotes.install_shape!()
    :ok = DataMigrations.mark_done("note_split", 1)
    Engram.Cache.clear_local(:note_split)

    on_exit(fn ->
      Engram.Cache.clear_local(:note_split)
      DataMigrations.reset_cache()
    end)

    # Prod's tenancy shape (hundreds of tenants), as the other notes plan
    # tests set it (`NotesGenericPlanTest`): one test vault is otherwise the
    # whole table, and a vault read looks as cheap as a key probe.
    Repo.query!("ALTER TABLE notes ALTER COLUMN user_id SET (n_distinct = 40)")
    Repo.query!("ALTER TABLE notes ALTER COLUMN vault_id SET (n_distinct = 40)")

    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    _ = Fixtures.insert_notes!(user, vault, for(i <- 1..732, do: %{path: "F#{i}/index.md"}))

    {:ok, keyless} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "K/index.md", "content" => "k"},
        actor: "api"
      )

    :ok = KeylessNotes.keyless!(keyless.id)
    [src] = Fixtures.insert_notes!(user, vault, [%{path: "zz/Source.md"}])
    %{user: user, vault: vault, src: src}
  end

  defp union(%{user: u, vault: v, src: src}) do
    :ok = Links.replace_links(u, v, src, Parser.extract("[[index]] [[F2/index]]"))
    me = self()
    {_, queries} = Engram.QueryRecorder.record(fn -> Links.links_for_note(u, src) end)
    Enum.find(queries, &(&1.pid == me and &1.sql =~ @union)) || flunk("no candidate union")
  end

  defp plans(ctx) do
    QueryPlan.fresh!("notes")
    %{sql: sql, params: params} = union(ctx)
    refute sql =~ ~s("path_id" IS NULL), sql
    QueryPlan.rls_plans(ctx.user.id, sql, params)
  end

  # The part that returns a keyless note (`stale`, on the small partial
  # `notes_link_keys_stale`): its buffers in `plan`.
  defp stale_buffers(plan) do
    case Regex.run(
           ~r/Index Scan using notes_link_keys_stale on notes \w+ .*?Buffers: shared hit=(\d+)/s,
           plan
         ) do
      [_, hits] -> String.to_integer(hits)
      _ -> flunk("no notes_link_keys_stale probe:\n#{plan}")
    end
  end

  # Ponytail: the `shortest` part (pre-release-M, unchanged here) hash-joins
  # the vault's live notes in this one-vault fixture on main too; it is
  # tracked apart, so this test pins only what release M changed.
  test "the keyless note comes from the stale part, O(1) in vault size", ctx do
    before = plans(ctx)

    _ =
      Fixtures.insert_notes!(ctx.user, ctx.vault, for(i <- 1..3_000, do: %{path: "B/n#{i}.md"}))

    later = plans(ctx)

    for {mode, plan} <- [custom: later.custom, generic: later.generic] do
      refute plan =~ "Seq Scan", "#{mode}:\n#{plan}"
      b0 = stale_buffers(Map.fetch!(before, mode))
      assert stale_buffers(plan) <= b0 + 2, "#{mode}: #{b0} before\n#{plan}"
    end
  end
end
