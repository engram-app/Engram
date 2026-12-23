defmodule EngramWeb.Plugs.CORSAppOriginsTest do
  @moduledoc """
  MCP Apps host origins (`MCP_APP_ORIGINS`, spec 2026-12-18 section 6.2):
  echoed only on the upload-link routes (redeem, the three `:upload_link`
  direct routes and `POST /api/logs`), never anywhere else. The route-table test
  fails if a future route at a link path, or a widened matcher, lets an app
  origin reach any other route.
  """
  use EngramWeb.ConnCase, async: false

  alias EngramWeb.Plugs.CORS

  @app "https://abc123.claudemcpcontent.com"
  @frontend "https://app.engram.page"

  @link_routes [
    {"POST", "/api/upload-links/redeem"},
    {"POST", "/api/attachment-uploads/direct"},
    {"POST", "/api/attachment-uploads/complete"},
    {"POST", "/api/attachment-uploads/:id/part-urls"},
    {"POST", "/api/logs"}
  ]

  setup do
    cors = Application.fetch_env(:engram, :cors_origin)
    apps = Application.fetch_env(:engram, :mcp_app_origins)

    on_exit(fn ->
      restore(:cors_origin, cors)
      restore(:mcp_app_origins, apps)
    end)

    Application.put_env(:engram, :cors_origin, [@frontend])
    Application.put_env(:engram, :mcp_app_origins, ["https://*.claudemcpcontent.com"])
    :ok
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:engram, key, value)
  defp restore(key, :error), do: Application.delete_env(:engram, key)

  defp preflight(path, method, origin) do
    build_conn()
    |> put_req_header("origin", origin)
    |> put_req_header("access-control-request-method", method)
    |> dispatch(@endpoint, "OPTIONS", path)
  end

  defp allow_origin(conn), do: get_resp_header(conn, "access-control-allow-origin")

  defp concrete(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", fn
      ":" <> _ -> "x123"
      "*" <> _ -> "a/b"
      seg -> seg
    end)
  end

  describe "the link routes" do
    test "echo an allowlisted app origin on preflight" do
      for {method, path} <- @link_routes do
        assert allow_origin(preflight(concrete(path), method, @app)) == [@app], path
      end
    end

    test "echo it on the actual request too (redeem answers 410 with the header)" do
      conn =
        build_conn()
        |> put_req_header("origin", @app)
        |> post("/api/upload-links/redeem", %{"token" => "eup_nope"})

      assert allow_origin(conn) == [@app]
    end

    test "an origin not in the list is not echoed" do
      for {method, path} <- @link_routes do
        conn = preflight(concrete(path), method, "https://evil.example")
        refute allow_origin(conn) == ["https://evil.example"], path
      end
    end

    test "null and the bare apex of a wildcard are not echoed" do
      assert allow_origin(preflight("/api/upload-links/redeem", "POST", "null")) == [@frontend]

      assert allow_origin(
               preflight("/api/upload-links/redeem", "POST", "https://claudemcpcontent.com")
             ) ==
               [@frontend]
    end

    test "with MCP_APP_ORIGINS unset (the default) nothing new is echoed" do
      Application.delete_env(:engram, :mcp_app_origins)
      assert allow_origin(preflight("/api/upload-links/redeem", "POST", @app)) == [@frontend]
    end

    test "no app origin gets Allow-Credentials" do
      for {method, path} <- @link_routes do
        conn = preflight(concrete(path), method, @app)
        assert get_resp_header(conn, "access-control-allow-credentials") == [], path
      end
    end

    test "reading logs stays closed to app origins" do
      assert allow_origin(preflight("/api/logs", "GET", @app)) == [@frontend]
    end

    test "only for POST: another method at a link path is not echoed" do
      assert allow_origin(preflight("/api/attachment-uploads/direct", "GET", @app)) == [@frontend]

      assert allow_origin(preflight("/api/attachment-uploads/direct", "DELETE", @app)) == [
               @frontend
             ]
    end

    test "the frontend origin keeps working on the link routes" do
      assert allow_origin(preflight("/api/attachment-uploads/direct", "POST", @frontend)) ==
               [@frontend]
    end
  end

  describe "every other route" do
    test "an app origin is not echoed on /api/notes or /api/mcp" do
      for path <- ["/api/notes", "/api/mcp", "/api/attachment-uploads/staged"] do
        assert allow_origin(preflight(path, "POST", @app)) == [@frontend], path
      end

      conn = build_conn() |> put_req_header("origin", @app) |> get("/api/notes")
      assert allow_origin(conn) == [@frontend]
    end

    test "route table: exactly the link routes echo an app origin" do
      routes = EngramWeb.Router.__routes__()

      echoed =
        for %{verb: verb, path: path} <- routes,
            method = verb |> to_string() |> String.upcase(),
            allow_origin(preflight(concrete(path), method, @app)) == [@app],
            uniq: true,
            do: {method, path}

      assert Enum.sort(echoed) == Enum.sort(@link_routes)

      # The set the router itself declares: redeem, the log ingest and every
      # route behind the upload-link session pipeline. A new link route fails
      # here until this test and the CORS plug both learn it.
      declared =
        for %{verb: verb, path: path} <- routes,
            method = verb |> to_string() |> String.upcase(),
            info =
              Phoenix.Router.route_info(EngramWeb.Router, method, concrete(path), "localhost"),
            path == "/api/upload-links/redeem" or {method, path} == {"POST", "/api/logs"} or
              :require_session_allow_upload_link in info.pipe_through,
            do: {method, path}

      assert Enum.sort(declared) == Enum.sort(@link_routes)
    end
  end

  test "link_route?/2 is the single path rule" do
    assert CORS.link_route?("POST", ["api", "attachment-uploads", "abc", "part-urls"])
    refute CORS.link_route?("POST", ["api", "attachment-uploads", "staged", "abc", "part-urls"])
    refute CORS.link_route?("PUT", ["api", "upload-links", "redeem"])
  end
end
