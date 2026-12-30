defmodule EngramWeb.SecurityEventsControllerTest do
  use EngramWeb.ConnCase, async: true

  alias Engram.Accounts

  setup %{conn: conn} do
    {:ok, conn: put_req_header(conn, "accept", "application/json"), user: insert(:user)}
  end

  defp as(conn, user) do
    user = ensure_external_id(user)
    {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  test "the caller's events, newest first, and nobody else's", %{conn: conn, user: user} do
    {:ok, _, key} = Accounts.create_api_key(user, "ci")
    :ok = Accounts.revoke_api_key(user, key.id)
    {:ok, _, _} = Accounts.create_api_key(insert(:user), "theirs")

    assert %{"events" => [revoked, created], "next_cursor" => nil} =
             conn |> as(user) |> get("/api/security-events") |> json_response(200)

    assert %{"kind" => "api_key_revoked", "name" => "ci", "connection" => nil} = revoked
    assert %{"kind" => "api_key_created"} = created

    assert Map.keys(created) |> Enum.sort() == ~w(connection id inserted_at kind name)
    assert {:ok, _, _} = DateTime.from_iso8601(created["inserted_at"])
  end

  test "pages with the cursor and caps the page size", %{conn: conn, user: user} do
    for n <- 1..3, do: {:ok, _, _} = Accounts.create_api_key(user, "k#{n}")

    assert %{"events" => [%{"name" => "k3"}], "next_cursor" => cursor} =
             conn |> as(user) |> get("/api/security-events?limit=1") |> json_response(200)

    assert %{"events" => [%{"name" => "k2"}, %{"name" => "k1"}], "next_cursor" => nil} =
             conn
             |> as(user)
             |> get("/api/security-events", %{cursor: cursor, limit: 1_000_000})
             |> json_response(200)

    # A cursor is worth nothing to another account.
    assert %{"error" => "invalid_cursor"} =
             conn
             |> as(insert(:user))
             |> get("/api/security-events", %{cursor: cursor})
             |> json_response(400)
  end

  test "refused without a session, and to an API key", %{conn: conn, user: user} do
    assert get(conn, "/api/security-events").status == 401

    {:ok, raw_key, _} = Accounts.create_api_key(user, "ci")
    lift_api_rps_cap!(user)

    assert %{"error" => "api_key_not_allowed"} =
             conn
             |> put_req_header("authorization", "Bearer #{raw_key}")
             |> get("/api/security-events")
             |> json_response(403)
  end
end
