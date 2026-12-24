defmodule EngramWeb.McpServerIconTest do
  @moduledoc """
  `serverInfo.icons`. The limits are Claude's ("Declare an app icon for
  Claude", claude.com/docs/connectors/building/mcp-apps/design-guidelines):
  one inline PNG or JPEG, 64 to 128 px, under 10 KB, and the whole
  `serverInfo` under about 16,000 characters or Claude drops all of it.
  """
  use EngramWeb.ConnCase, async: true

  alias EngramWeb.McpController

  @server_info "io.modelcontextprotocol/serverInfo"

  setup %{conn: conn} do
    {:ok, api_key, _} = Engram.Accounts.create_api_key(insert(:user), "test-key")
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}")}
  end

  defp initialize(conn, version) do
    conn
    |> post("/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{"protocolVersion" => version}
    })
    |> json_response(200)
    |> get_in(["result", "serverInfo"])
  end

  defp modern(conn, method) do
    version = "2026-07-28"

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => version,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    conn
    |> put_req_header("mcp-protocol-version", version)
    |> put_req_header("mcp-method", method)
    |> post("/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => %{"_meta" => meta}
    })
    |> json_response(200)
    |> get_in(["result", "_meta", @server_info])
  end

  test "every handshake carries one inline PNG within Claude's limits", %{conn: conn} do
    for version <- McpController.legacy_protocol_versions() do
      info = conn |> recycle() |> initialize(version)
      assert String.length(Jason.encode!(info)) < 16_000

      # Exactly these keys: `sizes` is an array in the released schema, but
      # clients built on TypeScript SDK 1.18 or rmcp 0.7 / 0.8.0 type it as a
      # string and would fail the whole handshake on it.
      assert [%{"src" => src, "mimeType" => "image/png"} = icon] = info["icons"]
      assert map_size(icon) == 2

      assert "data:image/png;base64," <> encoded = src
      png = Base.decode64!(encoded)
      assert byte_size(png) < 10_000

      assert <<0x89, "PNG\r\n", 0x1A, "\n", _len::32, "IHDR", w::32, h::32, _::binary>> = png
      assert w == h and w in 64..128
    end
  end

  test "server/discover, the modern handshake, carries it too", %{conn: conn} do
    assert modern(conn, "server/discover") == McpController.handshake_server_info()
  end

  test "no other modern reply does", %{conn: conn} do
    assert modern(conn, "tools/list") == McpController.server_info()
    refute Map.has_key?(McpController.server_info(), "icons")
  end
end
