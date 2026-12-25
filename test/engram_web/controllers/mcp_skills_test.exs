defmodule EngramWeb.McpSkillsTest do
  @moduledoc "The MCP skills extension on the wire (`Engram.MCP.Skills`)."
  use EngramWeb.ConnCase, async: true

  alias Engram.MCP.Skills

  @modern "2026-07-28"
  @extension "io.modelcontextprotocol/skills"
  @save "skill://save/SKILL.md"

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)
    Engram.ServiceConfig.put_override(:mcp_skills, true)
    %{conn: put_req_header(conn, "authorization", "Bearer #{key}")}
  end

  defp rpc(conn, method, params, status \\ 200) do
    # The client does not name the extension: Claude need not either.
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    conn
    |> put_req_header("mcp-protocol-version", @modern)
    |> post("/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    })
    |> json_response(status)
  end

  test "discover, list, get and read agree on a skill", %{conn: conn} do
    capabilities = rpc(conn, "server/discover", %{})["result"]["capabilities"]
    assert capabilities["extensions"] == %{@extension => %{}}
    assert is_map(capabilities["resources"])

    list = rpc(conn, "skills/list", %{})["result"]
    assert %{"resultType" => "complete", "cacheScope" => "public", "ttlMs" => ttl} = list
    assert is_integer(ttl)
    entry = Enum.find(list["skills"], &(&1["uri"] == @save))

    get = rpc(conn, "skills/get", %{"uri" => @save})["result"]
    assert %{"resultType" => "complete", "skill" => ^entry, "cacheScope" => "public"} = get

    read = rpc(conn, "resources/read", %{"uri" => @save})["result"]
    assert [%{"uri" => @save, "mimeType" => "text/markdown", "text" => text}] = read["contents"]
    assert [%{"digest" => "sha256:" <> digest, "size" => size}] = entry["resources"]
    assert Base.encode16(:crypto.hash(:sha256, text), case: :lower) == digest
    assert byte_size(text) == size
  end

  test "an unknown skill is -32602", %{conn: conn} do
    for uri <- ["skill://nope/SKILL.md", "skill://save/other.md", 5, nil] do
      assert rpc(conn, "skills/get", %{"uri" => uri})["error"]["code"] == -32_602
    end

    assert rpc(conn, "resources/read", %{"uri" => "skill://nope/SKILL.md"})["error"]["code"] ==
             -32_602
  end

  test "with the flag off nothing is declared or served", %{conn: conn} do
    assert [_ | _] = rpc(conn, "skills/list", %{})["result"]["skills"]
    Engram.ServiceConfig.put_override(:mcp_skills, false)

    refute Map.has_key?(rpc(conn, "server/discover", %{})["result"]["capabilities"], "extensions")
    assert rpc(conn, "skills/list", %{}, 404)["error"]["code"] == -32_601
    assert rpc(conn, "skills/get", %{"uri" => @save}, 404)["error"]["code"] == -32_601
    assert rpc(conn, "resources/read", %{"uri" => @save})["error"]["code"] == -32_602
    assert Skills.get(@save) == :error
  end
end
