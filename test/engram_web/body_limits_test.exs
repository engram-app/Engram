defmodule EngramWeb.BodyLimitsTest do
  @moduledoc """
  A request body is decoded before auth only up to `BodyLimits.public_bytes/0`;
  the authenticated API pipeline parses up to `BodyLimits.max_bytes/0`, and
  only after `Plugs.Auth` accepted the caller. Every body up to 11 MB used to
  be decoded for anyone, on any path, before routing or any rate limit.
  """
  use EngramWeb.ConnCase, async: false

  alias EngramWeb.BodyLimits

  # A JSON array of small terms: the cheapest bytes for a client, and the
  # largest decoded term per byte for the server.
  defp json_of(bytes), do: "[" <> String.duplicate("0,", div(bytes, 2)) <> "0]"

  defp raw_post(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, body)
  end

  test "the limits are ordered and the public one is small" do
    assert BodyLimits.public_bytes() <= 1_000_000
    assert BodyLimits.public_bytes() < BodyLimits.max_bytes()
    assert EngramWeb.Endpoint.max_body_bytes() == BodyLimits.max_bytes()
  end

  test "an unauthenticated route refuses a body over the public limit" do
    body = json_of(BodyLimits.public_bytes() + 10)

    for path <- ["/webhooks/paddle", "/api/auth/device", "/no/such/route"] do
      assert_error_sent(413, fn -> raw_post(build_conn(), path, body) end)
    end
  end

  test "an unauthenticated route still parses a body under the public limit" do
    conn = raw_post(build_conn(), "/webhooks/paddle", ~s({"event_type":"x"}))
    # Parsed (the signature check refuses it after), not refused for size.
    refute conn.status == 413
    assert conn.body_params == %{"event_type" => "x"}
  end

  test "the authenticated pipeline does not parse a body before auth" do
    body = json_of(BodyLimits.public_bytes() * 2)

    # The router matches the decoded path, so the last two are the same routes.
    for path <- ["/api/notes", "/api/mcp", "/api/n%6Ftes", "/api/m%63p"] do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer garbage")
        |> raw_post(path, body)

      assert conn.status == 401
      assert %Plug.Conn.Unfetched{} = conn.body_params
    end
  end

  test "the refusal names the route of the decoded path" do
    body = json_of(BodyLimits.public_bytes() + 10)

    log =
      ExUnit.CaptureLog.capture_log([metadata: [:route]], fn ->
        assert_error_sent(413, fn -> raw_post(build_conn(), "/api/%61uth/device", body) end)
      end)

    assert log =~ "route=EngramWeb.DeviceAuthController#start"
  end

  describe "authenticated" do
    setup :authed_api_conn

    test "a note body over the public limit is accepted after auth", %{conn: conn} do
      content = String.duplicate("a", BodyLimits.public_bytes() + 100)

      resp =
        conn
        |> put_req_header("x-plugin-version", "9.9.9")
        |> post("/api/notes", %{path: "big.md", content: content, mtime: 1.0})

      assert json_response(resp, 200)["note"]["path"] == "big.md"
    end

    test "the authenticated ceiling still applies", %{conn: conn} do
      body = json_of(BodyLimits.max_bytes() + 10)
      assert_error_sent(413, fn -> raw_post(conn, "/api/notes", body) end)
    end

    test "a small account route keeps the public limit", %{conn: conn} do
      body = Jason.encode!(%{name: String.duplicate("a", BodyLimits.public_bytes())})

      assert_error_sent(413, fn ->
        conn |> put_req_header("content-type", "application/json") |> patch("/api/me", body)
      end)
    end
  end
end
