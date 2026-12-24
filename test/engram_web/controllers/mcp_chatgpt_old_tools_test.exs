defmodule EngramWeb.McpChatgptOldToolsTest do
  @moduledoc """
  OpenAI drops a tool from a published plugin as soon as a scan no longer sees
  it, and holds a new one until its checks pass. So ChatGPT keeps the replaced
  tools listed beside the new ones; every other client gets the new list.
  """
  use EngramWeb.ConnCase, async: true

  alias Engram.MCP.Tools
  alias Engram.Test.GoldenFixture

  @chatgpt "https://chatgpt.com/oauth/client.json"

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    insert(:vault, user: user)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{user: user, api_key: api_key, new: Enum.map(Tools.wire_list(), & &1["name"])}
  end

  defp client(url) do
    # The id a grant's claims carry: the row's own, not the document's URL.
    Engram.Repo.insert!(
      %Engram.OAuth.Client{cimd_url: url, client_name: "App", redirect_uris: [url]},
      skip_tenant_check: true
    ).client_id
  end

  defp token(user, claims),
    do: user |> ensure_external_id() |> Engram.Accounts.generate_jwt(claims)

  defp listed(bearer, headers \\ []) do
    conn = put_req_header(build_conn(), "authorization", "Bearer #{bearer}")

    Enum.reduce(headers, conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> post("/api/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
    |> json_response(200)
    |> get_in(["result", "tools"])
  end

  defp names(tools), do: Enum.map(tools, & &1["name"])

  # Descriptions may be reworded; what a caller sends and gets back may not.
  defp shape(%{} = map) do
    for {k, v} <- map, not (k == "description" and is_binary(v)), into: %{}, do: {k, shape(v)}
  end

  defp shape(list) when is_list(list), do: Enum.map(list, &shape/1)
  defp shape(other), do: other

  test "a token issued to ChatGPT lists every tool 0.125.0 listed, and the new ones", ctx do
    %{"tools" => then} = GoldenFixture.read!("test/support/fixtures/mcp_tools_0_125_0.json")
    # No user agent and no clientInfo: OpenAI documents neither for its scan.
    now = listed(token(ctx.user, %{"scope" => "mcp", "client_id" => client(@chatgpt)}))

    assert names(then) -- names(now) == []
    assert ctx.new -- names(now) == []
    assert names(now) == Enum.uniq(names(now))

    now = Map.new(now, &{&1["name"], &1})

    # get_notes gained `cursor` and lists no outputSchema; `McpOldClientTest`
    # proves its replies still fit the published one.
    {[get_notes], others} = Enum.split_with(then, &(&1["name"] == "get_notes"))
    was = shape(get_notes["inputSchema"])
    is = shape(now["get_notes"]["inputSchema"])
    assert Map.delete(is["properties"], "cursor") == was["properties"]
    assert is["required"] == was["required"]

    for tool <- others, tool["name"] not in ctx.new do
      for key <- ["inputSchema", "outputSchema", "annotations"],
          do: assert(shape(now[tool["name"]][key]) == shape(tool[key]), "#{tool["name"]} #{key}")
    end
  end

  test "ChatGPT's user agent is enough", ctx do
    assert "get_notes" in names(listed(ctx.api_key, [{"user-agent", "openai-mcp/1.0.0"}]))
  end

  test "every other client gets the new list alone", ctx do
    assert names(listed(ctx.api_key)) == ctx.new
    assert names(listed(ctx.api_key, [{"user-agent", "claude-code/2.1.357"}])) == ctx.new

    for url <- ["https://claude.ai/oauth/client.json", "https://chatgpt.com.evil.example/c.json"] do
      claims = %{"scope" => "mcp", "client_id" => client(url)}
      assert names(listed(token(ctx.user, claims))) == ctx.new
    end

    assert names(listed(token(ctx.user, %{"scope" => "mcp", "client_id" => "gone"}))) == ctx.new
  end

  test "a read-only ChatGPT grant lists no write tool, old or new", ctx do
    claims = %{"scope" => "mcp:read", "client_id" => client(@chatgpt)}
    got = names(listed(token(ctx.user, claims)))

    assert "get_notes" in got
    refute Enum.any?(got, &Tools.writes_vault?/1)
  end

  test "create_upload_link follows its own flag, and the overlap flag ends it all", ctx do
    chatgpt = fn -> names(listed(ctx.api_key, [{"user-agent", "openai-mcp/1.0.0"}])) end
    refute "create_upload_link" in chatgpt.()

    Engram.ServiceConfig.put_override(:direct_attachments, true)
    Engram.ServiceConfig.put_override(:mcp_upload_links, true)
    assert "create_upload_link" in chatgpt.()

    Engram.ServiceConfig.put_override(:mcp_chatgpt_old_tools, false)
    assert chatgpt.() == ctx.new
  end

  test "get_notes says that format text still sends each note twice", ctx do
    token = token(ctx.user, %{"scope" => "mcp", "client_id" => client(@chatgpt)})
    get_notes = Enum.find(listed(token), &(&1["name"] == "get_notes"))
    vault = hd(Engram.Vaults.list_vaults(ctx.user))
    note = %{"path" => "A.md", "content" => "body", "mtime" => 1.0}
    {:ok, _} = Engram.Notes.upsert_note(ctx.user, vault, note, actor: "api")

    reply =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> call_tool("get_notes", %{"paths" => ["A.md"], "format" => "text"})
      |> json_response(200)

    assert %{"notes" => [%{"content" => "body" <> _}]} = reply["result"]["structuredContent"]
    text = get_notes["inputSchema"]["properties"]["format"]["description"]
    assert text =~ ~r/text[^.]*twice/, text
  end

  test "with the overlap over, tools/list does not look up the OAuth client", ctx do
    Engram.ServiceConfig.put_override(:mcp_chatgpt_old_tools, false)
    claims = %{"scope" => "mcp", "client_id" => client("https://claude.ai/oauth/client.json")}
    token = token(ctx.user, claims)

    {_, queries} = Engram.QueryRecorder.record(fn -> listed(token) end)
    assert Enum.filter(queries, &(&1.pid == self() and &1.sql =~ "oauth_clients")) == []
  end
end
