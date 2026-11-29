defmodule EngramWeb.ManifestLocationFoldTest do
  # Release N: `/sync/manifest` reads the notes' location columns in its one
  # notes statement (`Location.listing_from/1`). Release M read them again in
  # a second statement and then the folder chains: prod measured two extra
  # reads per manifest that lists notes (about +33.5 ms mean, 0.99.0,
  # 2026-11-29). The chain read runs only when a listed note is derivable,
  # so a manifest that lists none adds nothing: why staging (a vault whose
  # notes had no current name) measured one extra read and prod two.
  use EngramWeb.ConnCase, async: false

  alias Engram.{Fixtures, Notes, QueryPlan, QueryRecorder}

  setup %{conn: conn} do
    user = insert(:user)
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  defp put_note(user, vault, path) do
    {:ok, _} = Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")
  end

  defp record_manifest(conn) do
    {resp, queries} = QueryRecorder.record(fn -> get(conn, "/api/sync/manifest") end)
    assert %{"notes" => notes} = json_response(resp, 200)
    {notes, queries}
  end

  defp chain_reads(queries),
    do: for(sql <- QueryPlan.reading(queries, "folders"), sql =~ ~s("notes_cascaded"), do: sql)

  test "a manifest listing notes reads notes once and the chains once", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    for i <- 1..5, do: put_note(u, v, "F#{i}/n#{i}.md")

    {notes, queries} = record_manifest(conn)
    assert length(notes) == 5
    assert Enum.sort(Enum.map(notes, & &1["path"])) == Enum.map(1..5, &"F#{&1}/n#{&1}.md")

    assert [_one] = QueryPlan.reading(queries, "notes")
    assert [_one] = chain_reads(queries)
  end

  test "a manifest listing no derivable note reads no chain", ctx do
    {[], queries} = record_manifest(ctx.conn)
    assert [_one] = QueryPlan.reading(queries, "notes")
    assert chain_reads(queries) == []
  end

  # A large vault: the notes statement is planned under the tenant (RLS,
  # engram_app), custom and generic, and reads only this vault's rows, by an
  # index bound on the vault, never a seq scan of notes. Not index-only:
  # `notes_manifest` does not carry the location columns (M's second read
  # was a heap read of the vault too); a covering index would make it so.
  test "the folded notes statement reads only the vault under RLS", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    for i <- 1..5, do: put_note(u, v, "F#{i}/n#{i}.md")
    _ = Fixtures.insert_notes!(u, v, for(i <- 1..400, do: %{"path" => "D#{rem(i, 20)}/d#{i}.md"}))
    Engram.Repo.query!("ANALYZE notes")

    {_, queries} = record_manifest(conn)
    me = self()

    [%{sql: sql, params: params}] =
      for %{sql: sql, pid: ^me} = q <- queries, sql =~ ~s(FROM "notes"), do: q

    for {kind, plan} <- QueryPlan.rls_plans(u.id, sql, params) do
      QueryPlan.assert_notes_reads_bound!(plan, "#{kind}")
    end
  end
end
