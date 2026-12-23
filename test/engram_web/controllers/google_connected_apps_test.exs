defmodule EngramWeb.GoogleConnectedAppsTest do
  # async: false, mutates the global :google_connected_apps_token app env.
  use EngramWeb.ConnCase, async: false

  @path "/.well-known/google-connected-apps"

  setup do
    prev = Application.get_env(:engram, :google_connected_apps_token)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:engram, :google_connected_apps_token, prev),
        else: Application.delete_env(:engram, :google_connected_apps_token)
    end)

    Application.put_env(:engram, :google_connected_apps_token, "tok_abc123")
    :ok
  end

  # The file Google Connected Console hands out, key for key.
  test "answers 200 with Google's JSON file, and no redirect", %{conn: conn} do
    conn = get(conn, @path)

    assert json_response(conn, 200) == %{"verification_tokens" => ["tok_abc123"]}
  end

  test "is reachable on the dedicated MCP host", %{conn: conn} do
    prev = Application.get_env(:engram, :host_rewrite)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:engram, :host_rewrite, prev),
        else: Application.delete_env(:engram, :host_rewrite)
    end)

    Application.put_env(:engram, :host_rewrite, mcp_host: "mcp.engram.page")

    assert %{conn | host: "mcp.engram.page"} |> get(@path) |> json_response(200)
  end

  test "is not publicly cacheable", %{conn: conn} do
    conn = get(conn, @path)

    assert conn.status == 200
    refute Enum.any?(get_resp_header(conn, "cache-control"), &(&1 =~ "public"))
  end

  test "404s when no token is configured", %{conn: conn} do
    for unset <- [nil, ""] do
      Application.put_env(:engram, :google_connected_apps_token, unset)
      assert get(recycle(conn), @path).status == 404
    end
  end
end
