defmodule EngramWeb.McpCreateUploadLinkTest do
  @moduledoc """
  The `create_upload_link` MCP tool (spec 2026-12-18 section 4.2): dark
  behind `mcp_upload_links`, a vault write, and the link it mints dies with
  the calling credential.
  """
  use EngramWeb.ConnCase, async: false

  alias Engram.Attachments.UploadLink
  alias Engram.Repo
  alias Engram.ServiceConfig

  setup :authed_api_conn

  setup %{user: user} do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:mcp_upload_links, true)
    insert(:subscription, user: user, tier: "pro", status: "active")
    :ok
  end

  defp listed?(conn) do
    conn
    |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/list",
      "params" => %{}
    })
    |> json_response(200)
    |> get_in(["result", "tools"])
    |> Enum.any?(&(&1["name"] == "create_upload_link"))
  end

  test "mints a link whose url carries the token in the fragment", %{conn: conn, user: user} do
    body = conn |> call_tool("create_upload_link", %{"folder" => "Inbox"}) |> json_response(200)
    result = body["result"]

    refute result["isError"]
    %{"url" => url, "folder" => "Inbox", "max_files" => 20} = result["structuredContent"]
    assert [base, "eup_" <> _] = String.split(url, "#", parts: 2)
    assert String.ends_with?(base, "/upload")

    # The issuing API key is recorded, so revoking it deletes the link.
    [link] = Repo.all(UploadLink, skip_tenant_check: true)
    assert link.user_id == user.id
    assert link.api_key_id != nil
  end

  test "unlisted and refused while the flag is off", %{conn: conn} do
    assert listed?(conn)

    ServiceConfig.put_override(:mcp_upload_links, false)
    refute listed?(recycle(conn))

    body =
      conn
      |> recycle()
      |> call_tool("create_upload_link", %{"folder" => "Inbox"})
      |> json_response(200)

    assert body["result"]["isError"]
    assert Repo.all(UploadLink, skip_tenant_check: true) == []
  end

  test "an invalid folder is a tool error", %{conn: conn} do
    body = conn |> call_tool("create_upload_link", %{"folder" => ".."}) |> json_response(200)
    assert body["result"]["isError"]
  end

  test "it is a vault write" do
    refute Engram.MCP.Tools.read_only?("create_upload_link")
    assert Engram.MCP.Tools.writes_vault?("create_upload_link")
  end
end
