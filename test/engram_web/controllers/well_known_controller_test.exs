defmodule EngramWeb.WellKnownControllerTest do
  use EngramWeb.ConnCase, async: true

  describe "GET /.well-known/oauth-protected-resource" do
    test "returns RFC 9728 protected resource metadata", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-protected-resource")
      body = json_response(conn, 200)

      assert is_binary(body["resource"])
      # No host_rewrite config in plain test conn (selfhost shape) → MCP is only
      # at the /api/mcp path, so that's the advertised resource. The bare-host
      # form is mcp_host-only; see WellKnownHostTest.
      assert String.ends_with?(body["resource"], "/api/mcp")
      assert is_list(body["authorization_servers"])
      assert body["authorization_servers"] != []
      assert Enum.all?(body["authorization_servers"], &is_binary/1)
    end

    test "advertises bearer token usage", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-protected-resource")
      body = json_response(conn, 200)

      assert "header" in body["bearer_methods_supported"]
    end

    # RFC 9728 §2 RECOMMENDS it; the MCP spec has clients read it to pick scopes.
    # `mcp:read` (#174) too: a client requesting every listed scope still gets
    # full access, since scopes are a union.
    test "advertises the mcp scopes", %{conn: conn} do
      body = conn |> get("/.well-known/oauth-protected-resource") |> json_response(200)
      assert body["scopes_supported"] == ["mcp", "mcp:read"]
    end

    test "responds with application/json content-type", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-protected-resource")

      assert ["application/json" <> _] = get_resp_header(conn, "content-type")
    end

    test "is edge-cacheable, and not marked private", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-protected-resource")

      # `private` is the specific thing that must not come back: it forbids a
      # SHARED cache (Cloudflare) from storing the response at all, which is
      # what pinned every MCP client connect to a Fargate round trip. Phoenix's
      # default is `max-age=0, private, must-revalidate`, so a future change
      # that drops the explicit header regresses silently and invisibly.
      assert ["public, max-age=300"] = get_resp_header(conn, "cache-control")
    end

    # `resource_documentation` is where a developer is sent to learn how to use
    # this resource, so a link that does not resolve is worse than the field
    # being absent — RFC 9728 makes it optional precisely so you can omit it.
    #
    # Derived as `<base>/docs` it resolved nowhere on any deployment:
    #   * mcp.engram.page/docs -> 404. HostRewrite admits only /api/mcp, /oauth
    #     and /.well-known/oauth-* on that host.
    #   * app.engram.page/docs -> 200, but it is the SPA shell. A 200 that is
    #     not documentation is the worse failure: nothing reports it as broken.
    #   * selfhost has no /docs route at all.
    #
    # The docs are published on the marketing site for every deployment, so the
    # value is a fixed absolute URL rather than anything host-derived.
    test "documentation link is absolute and not derived from the dialed host", %{conn: conn} do
      body =
        %{conn | host: "engram.ax"}
        |> get("/.well-known/oauth-protected-resource")
        |> json_response(200)

      assert body["resource_documentation"] == "https://engram.page/docs/mcp"
      refute body["resource_documentation"] =~ "engram.ax"
    end
  end

  # RFC 9728 §3.1: for a resource with a path (`https://host/api/mcp`), the
  # metadata URL inserts `/.well-known/oauth-protected-resource` BEFORE that
  # path. A strict client derives this from the resource it dialed and tries it
  # FIRST. We served only the root form, so this 404'd and only clients with a
  # fallback (MCPJam, Claude) ever reached discovery — the rest could not find
  # the authorization server at all.
  #
  # The root form stays: on the dedicated MCP host the advertised resource IS
  # the bare host (#634 / WellKnownHostTest), and for a root resource the root
  # well-known is the spec-correct location.
  describe "GET /.well-known/oauth-protected-resource/api/mcp (RFC 9728 §3.1)" do
    test "serves the same metadata as the root form", %{conn: conn} do
      path_scoped = json_response(get(conn, "/.well-known/oauth-protected-resource/api/mcp"), 200)
      root = json_response(get(conn, "/.well-known/oauth-protected-resource"), 200)

      assert path_scoped == root
    end

    test "advertises a resource matching the URL the client dialed", %{conn: conn} do
      body = json_response(get(conn, "/.well-known/oauth-protected-resource/api/mcp"), 200)

      # Strict clients abort when `resource` != the URL they resolved metadata
      # for. In the selfhost/test shape that is the /api/mcp path form.
      assert String.ends_with?(body["resource"], "/api/mcp")
    end
  end

  describe "GET /.well-known/oauth-authorization-server" do
    test "is edge-cacheable, and not marked private", %{conn: conn} do
      # Same contract as the protected-resource document above. Both are probed
      # by every MCP client on every connect, so both must stay shared-cacheable.
      conn = get(conn, "/.well-known/oauth-authorization-server")

      assert ["public, max-age=300"] = get_resp_header(conn, "cache-control")
    end

    test "returns RFC 8414 server metadata with required fields", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-authorization-server")
      body = json_response(conn, 200)

      assert is_binary(body["issuer"])
      assert String.ends_with?(body["authorization_endpoint"], "/oauth/authorize")
      assert String.ends_with?(body["token_endpoint"], "/oauth/token")
      assert String.ends_with?(body["registration_endpoint"], "/oauth/register")
      assert String.ends_with?(body["revocation_endpoint"], "/oauth/revoke")
    end

    test "requires PKCE S256 (no plain)", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-authorization-server")
      body = json_response(conn, 200)

      assert "S256" in body["code_challenge_methods_supported"]
      refute "plain" in body["code_challenge_methods_supported"]
    end

    test "advertises authorization_code + refresh_token grants", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-authorization-server")
      body = json_response(conn, 200)

      assert "authorization_code" in body["grant_types_supported"]
      assert "refresh_token" in body["grant_types_supported"]
    end

    test "advertises code response type", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-authorization-server")
      body = json_response(conn, 200)

      assert "code" in body["response_types_supported"]
    end

    test "advertises mcp scope", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-authorization-server")
      body = json_response(conn, 200)

      assert "mcp" in body["scopes_supported"]
      # Refresh tokens are always issued, so say so (#1974).
      assert "offline_access" in body["scopes_supported"]
    end

    # Meta Muse's directory requires a Read Only option on OAuth connectors.
    test "advertises the mcp:read scope", %{conn: conn} do
      body = json_response(get(conn, "/.well-known/oauth-authorization-server"), 200)

      assert "mcp:read" in body["scopes_supported"]
    end

    test "the protected resource advertises both scopes", %{conn: conn} do
      body = json_response(get(conn, "/.well-known/oauth-protected-resource"), 200)

      assert body["scopes_supported"] == ["mcp", "mcp:read"]
    end

    test "advertises every auth method some registration path accepts", %{
      conn: conn
    } do
      conn = get(conn, "/.well-known/oauth-authorization-server")
      body = json_response(conn, 200)

      # This list is the UNION across registration paths, not any single path's
      # policy. The split is deliberate:
      #
      #   none                | DCR and CIMD
      #   client_secret_post  | DCR only — the secret is minted at registration
      #   client_secret_basic | DCR only — same reason
      #   private_key_jwt     | CIMD only — keys come from the document's jwks_uri
      #
      # So a client CAN read this list and pick a method its own path refuses.
      # That mismatch is real and tracked in #1634. It is not fixed by
      # shortening the list: every entry is genuinely accepted somewhere, and
      # dropping one silently breaks that path instead. `private_key_jwt` in
      # particular has to stay — ChatGPT reads this list to decide what to send,
      # and omitting it is what left it unable to connect at all (#1633).
      #
      # "none" must remain FIRST-CLASS: Claude picks CIMD only when it is
      # advertised, and every existing public PKCE client depends on it.
      assert "none" in body["token_endpoint_auth_methods_supported"]

      assert body["token_endpoint_auth_methods_supported"] == [
               "none",
               "private_key_jwt",
               "client_secret_post",
               "client_secret_basic"
             ]
    end

    # RFC 8414 §2: listing `private_key_jwt` makes the signing-alg list
    # REQUIRED, and the revocation endpoint authenticates the same way the
    # token endpoint does, so it advertises the same methods.
    test "advertises signing algs and revocation auth methods", %{conn: conn} do
      body = conn |> get("/.well-known/oauth-authorization-server") |> json_response(200)

      assert "RS256" in body["token_endpoint_auth_signing_alg_values_supported"]
      refute "none" in body["token_endpoint_auth_signing_alg_values_supported"]

      refute Enum.any?(
               body["token_endpoint_auth_signing_alg_values_supported"],
               &String.starts_with?(&1, "HS")
             )

      assert body["revocation_endpoint_auth_methods_supported"] ==
               body["token_endpoint_auth_methods_supported"]

      assert body["revocation_endpoint_auth_signing_alg_values_supported"] ==
               body["token_endpoint_auth_signing_alg_values_supported"]
    end

    test "responds with application/json content-type", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-authorization-server")

      assert ["application/json" <> _] = get_resp_header(conn, "content-type")
    end
  end

  # This key is not cosmetic capability signalling. Claude picks CIMD only when
  # the metadata advertises BOTH "none" in token_endpoint_auth_methods_supported
  # and this key, and once it does it stops choosing DCR with NO silent fallback.
  # So this assertion is really about the contract: if the key is ever removed or
  # gated, Claude Code stops using CIMD and silently reverts to anonymous DCR
  # registrations — the exact gap #1148 existed to close, and nothing else would
  # notice.
  describe "client_id_metadata_document_supported" do
    test "is advertised, unconditionally", %{conn: conn} do
      body = conn |> get("/.well-known/oauth-authorization-server") |> json_response(200)

      assert body["client_id_metadata_document_supported"] == true
    end

    # Both halves of the precondition have to hold together: Claude checks for
    # "none" AND the CIMD key, so losing either one silently drops it back to DCR.
    test "advertises both halves of the CIMD precondition together", %{conn: conn} do
      body = conn |> get("/.well-known/oauth-authorization-server") |> json_response(200)

      assert "none" in body["token_endpoint_auth_methods_supported"]
      assert body["client_id_metadata_document_supported"] == true
    end
  end

  describe "GET /.well-known/mcp/server-card.json" do
    # SEP-1649. Smithery and MCPRush fall back to it when the OAuth wall stops
    # them scanning `tools/list` themselves.
    test "lists exactly the tools `tools/list` serves", %{conn: conn} do
      body = conn |> get("/.well-known/mcp/server-card.json") |> json_response(200)

      assert body["tools"] == Engram.MCP.Tools.wire_list()
      assert body["tools"] != []
    end

    test "declares OAuth as required", %{conn: conn} do
      body = conn |> get("/.well-known/mcp/server-card.json") |> json_response(200)

      assert body["authentication"] == %{"required" => true, "schemes" => ["oauth2"]}
    end

    test "carries serverInfo, the served prompts and the resource template", %{conn: conn} do
      body = conn |> get("/.well-known/mcp/server-card.json") |> json_response(200)

      # The real build version, the same number /api/health reports. It was a
      # literal "0.1.0" that no release ever moved.
      assert body["serverInfo"] == %{
               "name" => "engram",
               "version" => to_string(Application.spec(:engram, :vsn)),
               "icons" => EngramWeb.McpController.handshake_server_info()["icons"]
             }

      assert body["resources"] == [Engram.MCP.Resources.template()]
      assert body["prompts"] == Engram.MCP.Prompts.wire_list()
    end

    test "tripwire: a new capability must be reflected in the card" do
      # Fails when a capability is added, pointing at
      # `WellKnownController.mcp_server_card/2`, which must then list it.
      assert Map.keys(EngramWeb.McpController.capabilities()) |> Enum.sort() ==
               ["completions", "prompts", "resources", "tools"]
    end

    test "needs no auth and is edge-cacheable", %{conn: conn} do
      conn = get(conn, "/.well-known/mcp/server-card.json")

      assert conn.status == 200
      assert ["public, max-age=300"] = get_resp_header(conn, "cache-control")
    end
  end
end
