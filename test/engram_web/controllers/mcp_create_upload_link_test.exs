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

  test "mints a link whose url carries the token in the fragment", %{conn: conn, user: user} do
    body = conn |> call_tool("create_upload_link", %{"folder" => "Inbox"}) |> json_response(200)
    result = body["result"]

    refute result["isError"]
    %{"url" => url, "folder" => "Inbox", "max_files" => 50} = result["structuredContent"]
    assert [base, "eup_" <> _] = String.split(url, "#", parts: 2)
    assert String.ends_with?(base, "/upload")

    # The issuing API key is recorded, so revoking it deletes the link.
    [link] = Repo.all(UploadLink, skip_tenant_check: true)
    assert link.user_id == user.id
    assert link.api_key_id != nil
  end

  test "refused while the flag is off", %{conn: conn} do
    ServiceConfig.put_override(:mcp_upload_links, false)

    body =
      conn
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

  describe "upload_attachment, which replaces it" do
    defp upload(conn, args),
      do: (conn |> call_tool("upload_attachment", args) |> json_response(200))["result"]

    test "source user is the default: the same link, recorded to the credential", %{conn: conn} do
      result = upload(conn, %{"folder" => "Inbox"})

      refute result["isError"]

      assert %{"source" => "user", "folder" => "Inbox", "url" => url} =
               result["structuredContent"]

      assert url =~ "/upload#eup_"
      assert [%{api_key_id: id}] = Repo.all(UploadLink, skip_tenant_check: true)
      assert id != nil
    end

    test "source user needs a folder, and mints nothing without one", %{conn: conn} do
      assert upload(conn, %{})["isError"]
      assert Repo.all(UploadLink, skip_tenant_check: true) == []
    end

    test "source agent returns the endpoints and mints no link, flag on or off", %{conn: conn} do
      for on <- [true, false] do
        ServiceConfig.put_override(:mcp_upload_links, on)
        result = conn |> recycle() |> upload(%{"source" => "agent"})
        assert %{"source" => "agent", "method" => "POST"} = result["structuredContent"]
      end

      assert Repo.all(UploadLink, skip_tenant_check: true) == []
    end

    test "it is a vault write in both modes" do
      refute Engram.MCP.Tools.read_only?("upload_attachment")
      assert Engram.MCP.Tools.writes_vault?("upload_attachment")
    end
  end
end
