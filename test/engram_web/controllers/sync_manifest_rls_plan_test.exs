defmodule EngramWeb.SyncManifestRlsPlanTest do
  # Release M: the manifest's notes statement planned as prod runs it, as
  # `engram_app` with the tenant set (FORCE RLS), custom AND generic plans
  # (`QueryPlan.rls_plans/3`). It reads the tenant's vault (O(its notes), by
  # design) and its keyless probe (`Location.moved_column/1`,
  # `WalkSql.named/0`: does the vault hold a note with no stored path?)
  # reads ONE `notes_path_live` entry, backward, whatever the vault's size:
  # never a forward scan of the vault's path index, never a seq scan, and
  # the same buffers in a vault five times larger. Other tenants' vaults
  # are seeded so a read wider than the tenant's vault shows.
  # Not async: ALTER TABLE statistics and the v5 CHECK swap.
  use EngramWeb.ConnCase, async: false

  alias Engram.{Fixtures, KeylessNotes, Notes, QueryPlan, QueryRecorder, Repo}

  # The keyless probe is sent only before release P's drop: after it every
  # note is found by name and nothing asks (`WalkSql.named_probe/1`). The
  # named read's plan on prod's shape is SyncManifestPlanTest's.
  setup %{conn: conn} do
    :ok = Fixtures.keyed_paths!()
    :ok = KeylessNotes.install_shape!()
    Repo.query!("ALTER TABLE notes ALTER COLUMN user_id SET (n_distinct = 40)")
    Repo.query!("ALTER TABLE notes ALTER COLUMN vault_id SET (n_distinct = 40)")

    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "A/k.md", "content" => "k"}, actor: "api")

    {:ok, bare} =
      Notes.upsert_note(user, vault, %{"path" => "A/n.md", "content" => "n"}, actor: "api")

    :ok = KeylessNotes.keyless!(bare.id)

    [{user, vault} | Fixtures.insert_tenants!(3)]
    |> Enum.flat_map(fn {u, v} -> build_list(300, :note, user: u, vault: v) end)
    |> Fixtures.insert_built!()

    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  # The notes statement the manifest sends (its render raises on the
  # decoys' random ciphertext; only the statement is wanted).
  defp manifest_notes(conn) do
    me = self()

    {_, queries} =
      QueryRecorder.record(fn ->
        try do
          get(conn, "/api/sync/manifest")
        rescue
          e in [RuntimeError, ArgumentError] -> e
        end
      end)

    Enum.find(queries, &(&1.pid == me and &1.sql =~ ~s|uuid_send(n0."id")|)) ||
      flunk("no manifest notes statement")
  end

  defp plans(%{conn: conn, user: user}) do
    QueryPlan.fresh!("notes")
    %{sql: sql, params: params} = manifest_notes(conn)
    QueryPlan.rls_plans(user.id, sql, params)
  end

  # The keyless probe's plan subtree: the InitPlan reading `notes z`
  # (`WalkSql.keyless/0`'s alias), whatever form the probe takes.
  defp probe(plan) do
    lines = String.split(plan, "\n")

    blocks =
      for {line, i} <- Enum.with_index(lines), line =~ ~r/^\s*InitPlan \d+$/ do
        depth = indent(line)
        rest = lines |> Enum.drop(i + 1) |> Enum.take_while(&(indent(&1) > depth))
        Enum.join([line | rest], "\n")
      end

    blocks
    |> Enum.filter(&(&1 =~ ~r/ on notes z\b/))
    |> Enum.min_by(&String.length/1, fn -> flunk("no keyless probe in:\n#{plan}") end)
  end

  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line))

  defp buffers(probe) do
    case Regex.run(~r/Buffers: shared hit=(\d+)/, probe) do
      [_, hits] -> String.to_integer(hits)
      _ -> 0
    end
  end

  test "the keyless probe reads one notes_path_live entry under RLS, flat in vault size", ctx do
    before = plans(ctx)

    Fixtures.insert_built!(build_list(1_200, :note, user: ctx.user, vault: ctx.vault))
    later = plans(ctx)

    for {mode, plan} <- [custom: later.custom, generic: later.generic] do
      p = probe(plan)
      msg = "#{mode} probe:\n#{p}\n\nwhole plan:\n#{plan}"
      assert p =~ "Index Scan Backward using notes_path_live on notes", msg
      assert p =~ ~r/Index Cond: \(vault_id = /, msg
      refute p =~ ~r/Index (Only )?Scan using notes_path_live/, msg
      refute p =~ "notes_user_vault_live", msg
      refute plan =~ "Seq Scan", msg

      b0 = buffers(probe(Map.fetch!(before, mode)))
      assert buffers(p) <= b0 + 1, "#{mode}: #{b0} buffers before 5x\n#{msg}"
      assert buffers(p) <= 4, msg
    end
  end
end
