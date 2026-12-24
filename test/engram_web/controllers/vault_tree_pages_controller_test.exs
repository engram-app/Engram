defmodule EngramWeb.VaultTreePagesControllerTest do
  use EngramWeb.ConnCase, async: true

  import OpenApiSpex.TestAssertions

  alias Engram.{ConcurrencyGate, Notes, ServiceConfig}

  setup %{conn: conn} do
    ctx = authed_api_conn(%{conn: conn})

    {:ok, _} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => "A/n.md", "content" => "x", "mtime" => 1.0},
        actor: "api"
      )

    ctx
  end

  test "page, changes and children answer the documented shape", %{conn: conn} do
    spec = EngramWeb.ApiSpec.spec()

    page = conn |> get(~p"/api/vault/tree/page") |> json_response(200)
    assert_schema(page, "VaultTreePage", spec)
    assert %{"folders" => [%{"id" => folder, "name" => "A"}], "notes" => [note]} = page
    assert note["parent_id"] == folder

    children =
      conn |> get(~p"/api/vault/tree/children?ids=root,#{folder}") |> json_response(200)

    assert_schema(children, "VaultTreePage", spec)
    assert children["folders"] == page["folders"] and children["notes"] == page["notes"]

    changes = conn |> get(~p"/api/vault/tree/changes?since=0") |> json_response(200)
    assert_schema(changes, "VaultTreePage", spec)
    assert changes["notes"] == page["notes"] and changes["head"] == page["head"]
  end

  test "no cache keeps a reply", %{conn: conn} do
    assert conn |> get(~p"/api/vault/tree/page") |> get_resp_header("cache-control") ==
             ["private, no-store"]
  end

  test "bad input is a 400 that names it", %{conn: conn} do
    many = Enum.map_join(1..51, ",", fn _ -> Ecto.UUID.generate() end)

    for {path, error} <- [
          {~p"/api/vault/tree/page?cursor=nope", "invalid_cursor"},
          {~p"/api/vault/tree/changes", "invalid_since"},
          {~p"/api/vault/tree/changes?since=-1", "invalid_since"},
          {~p"/api/vault/tree/changes?since=9223372036854775808", "invalid_since"},
          {~p"/api/vault/tree/children", "invalid_ids"},
          {~p"/api/vault/tree/children?ids=x", "invalid_ids"},
          {~p"/api/vault/tree/children?ids=#{many}", "invalid_ids"},
          {"/api/vault/tree/children?ids[]=root", "invalid_ids"}
        ] do
      assert %{"error" => ^error} = conn |> get(path) |> json_response(400)
    end
  end

  test "a busy walk is a 429 to retry, and a click still answers", %{conn: conn, vault: vault} do
    gate = start_supervised!({ConcurrencyGate, limit: 5, per_key: 1, max_waiting: 4})
    ServiceConfig.put_override(:vault_tree_walk_gate, gate: gate, acquire_timeout: 20)
    test = self()

    start_supervised!(
      {Task,
       fn ->
         :ok = ConcurrencyGate.acquire(gate, vault.id, 1_000)
         send(test, :held)
         Process.sleep(:infinity)
       end}
    )

    assert_receive :held, 2_000
    resp = get(conn, ~p"/api/vault/tree/page")
    assert %{"error" => "rate_limited"} = json_response(resp, 429)
    assert [_] = get_resp_header(resp, "retry-after")
    assert conn |> get(~p"/api/vault/tree/children?ids=root") |> json_response(200)
  end
end
