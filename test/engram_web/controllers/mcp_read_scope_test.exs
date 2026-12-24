defmodule EngramWeb.McpReadScopeTest do
  @moduledoc """
  The `mcp:read` OAuth scope (#174, first slice): a grant the user (or the
  client) narrowed to read-only. Every token here comes out of the real
  consent -> /oauth/token chain, so the scope under test is the one the server
  actually mints, not a hand-built claim.
  """
  use EngramWeb.ConnCase, async: true

  import Engram.OAuthHelpers, only: [code_from_redirect: 1, pkce_pair: 0]

  alias Engram.MCP.Tools
  alias Engram.OAuth

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    user = ensure_external_id(user)
    vault = insert(:vault, user: user, is_default: true)

    {:ok, _} =
      Engram.Notes.upsert_note(
        user,
        vault,
        %{"path" => "a.md", "content" => "hello", "mtime" => 1.0},
        actor: "api"
      )

    {:ok, client} =
      OAuth.register_client(%{
        "redirect_uris" => ["https://muse.example/callback"],
        "client_name" => "Muse"
      })

    %{user: user, vault: vault, client: client}
  end

  defp session(conn, user) do
    {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  # Runs consent as the user, then exchanges the code. Returns the token body.
  defp grant(user, client, scope, consent_extras \\ %{}) do
    {verifier, challenge} = pkce_pair()
    redirect_uri = hd(client.redirect_uris)

    params =
      Map.merge(
        %{
          "client_id" => client.client_id,
          "redirect_uri" => redirect_uri,
          "response_type" => "code",
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "state" => "s",
          "scope" => scope
        },
        consent_extras
      )
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    consent = build_conn() |> session(user) |> post("/api/oauth/authorize/consent", params)
    code = consent |> json_response(200) |> Map.fetch!("redirect_uri") |> code_from_redirect()

    build_conn()
    |> post("/oauth/token", %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => redirect_uri,
      "client_id" => client.client_id,
      "code_verifier" => verifier
    })
    |> json_response(200)
  end

  defp bearer(conn, %{"access_token" => token}),
    do: put_req_header(conn, "authorization", "Bearer #{token}")

  defp tool_names(conn) do
    conn
    |> post("/api/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
    |> json_response(200)
    |> get_in(["result", "tools"])
    |> Enum.map(& &1["name"])
  end

  # Refused as a tool result, not a protocol error, so it can carry the
  # sign-in challenge.
  defp refusal(body) do
    refute body["error"]
    assert %{"isError" => true, "content" => [%{"text" => text}]} = body["result"]
    text
  end

  # Every tool a client is served: dark tools stay unlisted while their flag
  # is off (it is, in these tests).
  defp full_names, do: for(t <- Tools.list(), not Tools.dark?(t.name), do: t.name)

  describe "issuance" do
    test "a client asking for mcp:read gets a token scoped mcp:read", %{user: u, client: c} do
      assert grant(u, c, "mcp:read")["scope"] == "mcp:read"
    end

    test "consent read_only downgrades a client that asked for mcp", %{user: u, client: c} do
      assert grant(u, c, "mcp", %{"read_only" => true})["scope"] == "mcp:read"
    end

    test "a client asking for mcp:read is not upgraded by read_only=false", %{
      user: u,
      client: c
    } do
      assert grant(u, c, "mcp:read", %{"read_only" => false})["scope"] == "mcp:read"
    end

    test "asking for both scopes is their union: full mcp", %{user: u, client: c} do
      refute grant(u, c, "mcp mcp:read")["scope"] == "mcp:read"
    end

    test "absent scope still defaults to full mcp", %{user: u, client: c} do
      assert grant(u, c, nil)["scope"] == "mcp"
    end

    test "refresh keeps mcp:read and never widens it", %{user: u, client: c} do
      first = grant(u, c, "mcp", %{"read_only" => true})

      refreshed =
        build_conn()
        |> post("/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => first["refresh_token"],
          "client_id" => c.client_id
        })
        |> json_response(200)

      assert refreshed["scope"] == "mcp:read"

      refute build_conn()
             |> bearer(refreshed)
             |> tool_names()
             |> Enum.any?(&Tools.writes_vault?/1)
    end
  end

  describe "MCP enforcement" do
    # Every tool that writes vault data is hidden; send_feedback writes
    # none (it reaches the Engram team), so it stays.
    test "tools/list under mcp:read lists no tool that writes vault data", %{user: u, client: c} do
      names = build_conn() |> bearer(grant(u, c, "mcp:read")) |> tool_names()

      assert "search_notes" in names
      assert "send_feedback" in names
      refute "write_note" in names
      assert names == Enum.reject(full_names(), &Tools.writes_vault?/1)
    end

    test "tools/list under mcp lists every tool", %{user: u, client: c} do
      assert build_conn() |> bearer(grant(u, c, "mcp")) |> tool_names() == full_names()
    end

    test "a grant made to ChatGPT also lists the tools it was published with", %{user: u} = ctx do
      chatgpt =
        ctx.client
        |> Ecto.Changeset.change(client_name: "ChatGPT")
        |> Engram.Repo.update!(skip_tenant_check: true)

      names = build_conn() |> bearer(grant(u, chatgpt, "mcp")) |> tool_names()
      assert full_names() -- names == []
      assert "get_notes" in names and "rename_note" in names
    end

    test "tools/list with a token that carries no scope lists every tool", %{user: u} do
      conn =
        put_req_header(build_conn(), "authorization", "Bearer #{Engram.Accounts.generate_jwt(u)}")

      assert tool_names(conn) == full_names()
    end

    test "calling a write tool under mcp:read is refused and writes nothing", %{
      user: u,
      vault: v,
      client: c
    } do
      body =
        build_conn()
        |> bearer(grant(u, c, "mcp:read"))
        |> call_tool("write_note", %{"path" => "new.md", "content" => "x"})
        |> json_response(200)

      assert refusal(body) =~ "read-only"
      assert {:error, :not_found} = Engram.Notes.get_note(u, v, "new.md")
    end

    # OpenAI, "Triggering authentication UI": the challenge needs both `error`
    # and `error_description`, and points at the resource metadata.
    test "the refusal asks ChatGPT to sign the user in for the write scope", %{
      user: u,
      client: c
    } do
      body =
        build_conn()
        |> bearer(grant(u, c, "mcp:read"))
        |> call_tool("write_note", %{"path" => "new.md", "content" => "x"})
        |> json_response(200)

      assert [challenge] = body["result"]["_meta"]["mcp/www_authenticate"]
      assert "Bearer " <> params = challenge

      params =
        Map.new(
          Regex.scan(~r/(\w+)="([^"]*)"/, params, capture: :all_but_first),
          &List.to_tuple/1
        )

      assert %{"error" => "insufficient_scope", "scope" => "mcp"} = params
      assert params["error_description"] != ""

      metadata = params["resource_metadata"] |> URI.parse() |> Map.fetch!(:path)
      assert build_conn() |> get(metadata) |> json_response(200) |> Map.has_key?("resource")
    end

    test "mcp:read is refused exactly the tools that write vault data", %{user: u, client: c} do
      token = grant(u, c, "mcp:read")

      for t <- Tools.wire_list(fn _name -> true end) do
        body =
          build_conn()
          |> bearer(token)
          |> call_tool(t["name"], %{"nope" => 1})
          |> json_response(200)

        # The scope gate answers before arguments are checked, so a tool the
        # grant may call gets as far as the bad argument.
        want =
          if Tools.writes_vault?(t["name"]),
            do: "read-only",
            else: ~s(Unknown argument "nope")

        assert refusal(body) =~ want, t["name"]
      end
    end

    # A client may request only the scope one tool declares. With `mcp:read`
    # on the read tools that would leave the user on a read-only connection
    # that neither consent nor Settings can widen.
    test "asking for any tool's declared scope gives every tool", %{user: u, client: c} do
      scopes =
        for t <- Tools.wire_list(), scheme <- t["securitySchemes"], do: scheme["scopes"]

      for scope <- scopes |> Enum.map(&Enum.join(&1, " ")) |> Enum.uniq() do
        names = build_conn() |> bearer(grant(u, c, scope)) |> tool_names()
        assert full_names() -- names == [], scope
      end
    end

    test "an API key with no writable vault is refused without a sign-in prompt", %{
      user: u,
      vault: v
    } do
      {:ok, key, _} =
        Engram.Accounts.create_api_key(u, "ro", {%{v.id => "read"}, "none"})

      body =
        build_conn()
        |> bearer(%{"access_token" => key})
        |> call_tool("write_note", %{"path" => "new.md", "content" => "x"})
        |> json_response(200)

      assert refusal(body) =~ "read-only"
      refute Map.has_key?(body["result"]["_meta"], "mcp/www_authenticate")
    end

    # It hands out where (and with which credential) to UPLOAD: a write.
    test "get_attachment_upload_target is neither listed nor callable under mcp:read", %{
      user: u,
      client: c
    } do
      token = grant(u, c, "mcp:read")
      refute "get_attachment_upload_target" in (build_conn() |> bearer(token) |> tool_names())

      body =
        build_conn()
        |> bearer(token)
        |> call_tool("get_attachment_upload_target", %{})
        |> json_response(200)

      assert refusal(body) =~ "read-only"
    end

    # It hands out where to READ an attachment, and the download it names
    # is a read: both work under mcp:read, with the same token.
    test "read_notes on an attachment, and its download, work under mcp:read", %{
      user: u,
      vault: v,
      client: c
    } do
      {:ok, _} = Engram.Attachments.upsert_attachment(u, v, %{path: "f.txt", content: "hi"})
      token = grant(u, c, "mcp:read")
      assert "read_notes" in (build_conn() |> bearer(token) |> tool_names())

      call = fn tool, args ->
        body = build_conn() |> bearer(token) |> call_tool(tool, args) |> json_response(200)
        refute body["error"]
        body["result"]["structuredContent"]
      end

      # The retired name still answers, and with the same address.
      %{"url" => url} = call.("get_attachment_download_target", %{"path" => "f.txt"})

      assert %{"notes" => [%{"attachment" => %{"url" => ^url}}]} =
               call.("read_notes", %{"paths" => ["f.txt"], "format" => "json"})

      conn =
        build_conn()
        |> bearer(token)
        |> put_req_header("x-vault-id", v.id)
        |> get(URI.parse(url) |> then(&"#{&1.path}?#{&1.query}"))

      assert response(conn, 200) == "hi"
    end

    # send_feedback is not read-only (it sends something), but it changes no
    # note and no vault: it reaches the Engram team. A read-only grant still
    # may tell us something is wrong.
    test "send_feedback, which writes no vault data, works under mcp:read", %{user: u, client: c} do
      body =
        build_conn()
        |> bearer(grant(u, c, "mcp:read"))
        |> call_tool("send_feedback", %{"message" => "hello", "initiated_by" => "user"})
        |> json_response(200)

      # Reached the tool: no JSON-RPC refusal from an access gate. (Whether
      # feedback is then collected depends on the install, not on access.)
      refute body["error"]
      assert %{"content" => [_ | _]} = body["result"]
    end

    test "a read tool under mcp:read still works", %{user: u, client: c} do
      conn =
        build_conn()
        |> bearer(grant(u, c, "mcp:read"))
        |> call_tool("read_notes", %{"paths" => ["a.md"]})

      assert tool_text(conn) =~ "hello"
    end

    test "a write tool under mcp still works", %{user: u, vault: v, client: c} do
      body =
        build_conn()
        |> bearer(grant(u, c, "mcp"))
        |> call_tool("write_note", %{"path" => "new.md", "content" => "x"})
        |> json_response(200)

      refute body["error"]
      assert {:ok, _} = Engram.Notes.get_note(u, v, "new.md")
    end
  end

  # An OAuth access token is bound to the MCP server (#1997): beside
  # `/api/mcp` it reaches only the attachment upload, which
  # get_attachment_upload_target tells clients to call with the same token.
  # Read-only must hold there; every other REST route refuses the token.
  describe "outside /api/mcp" do
    test "an upload under mcp:read is refused and stores nothing", %{
      user: u,
      vault: v,
      client: c
    } do
      conn =
        build_conn()
        |> bearer(grant(u, c, "mcp:read"))
        |> put_req_header("x-vault-id", v.id)
        |> post("/api/attachments", %{"path" => "f.txt", "content_base64" => "aGk="})

      assert json_response(conn, 403)["error"] == "read_only_grant"
      assert {:ok, nil} = Engram.Fixtures.get_attachment(u, v, "f.txt")

      # The same upload under mcp stores it: the body is valid, so the
      # refusal above is the scope.
      conn =
        build_conn()
        |> bearer(grant(u, c, "mcp"))
        |> put_req_header("x-vault-id", v.id)
        |> post("/api/attachments", %{"path" => "f.txt", "content_base64" => "aGk="})

      assert conn.status in 200..201, conn.resp_body
      assert {:ok, %{}} = Engram.Fixtures.get_attachment(u, v, "f.txt")
    end

    test "a REST read under mcp:read is 401: the token is not for REST", %{
      user: u,
      vault: v,
      client: c
    } do
      conn =
        build_conn()
        |> bearer(grant(u, c, "mcp:read"))
        |> put_req_header("x-vault-id", v.id)
        |> get("/api/tags")

      assert conn.status == 401
      assert get_resp_header(conn, "www-authenticate") == [~s(Bearer error="invalid_token")]
    end
  end

  # `vaults` queries THIS process runs inside `fun` (the file is async).
  defp vault_queries(fun) do
    me = self()
    {_, queries} = Engram.QueryRecorder.record(fun)
    Enum.count(queries, &(&1.pid == me and &1.source == "vaults"))
  end

  # An unrestricted grant writes everywhere: nothing to compute, so listing
  # tools never reads the vault list. The factory vault's name is not
  # encrypted under the user's DEK, so the list never caches (a failed
  # decrypt is not cached) and every reader queries: the one expected is the
  # onboarding gate's (`Vaults.has_vault?/1`); `tools/list` adds none.
  describe "an unrestricted grant" do
    test "lists write tools without reading the vault list", %{user: u, client: c} do
      conn = bearer(build_conn(), grant(u, c, "mcp"))

      n =
        ExUnit.CaptureLog.with_log(fn ->
          vault_queries(fn -> assert "write_note" in tool_names(conn) end)
        end)
        |> elem(0)

      assert n == 1
    end
  end
end
