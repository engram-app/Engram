defmodule Engram.MCP.HandlersDownloadTargetTest do
  use Engram.DataCase, async: false

  alias Engram.MCP.Handlers
  alias Engram.MCP.Tools

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    vault = insert(:vault, user: user)

    prev = Application.get_env(:engram, :host_rewrite)

    # Restore by DELETING when it was unset: see HandlersUploadTargetTest.
    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:engram, :host_rewrite),
        else: Application.put_env(:engram, :host_rewrite, prev)
    end)

    {:ok, _} =
      Engram.Attachments.upsert_attachment(user, vault, %{
        path: "Pics/my photo #1.png",
        content: "png-bytes",
        mime_type: "image/png"
      })

    %{user: user, vault: vault}
  end

  defp call(ctx, path),
    do: Handlers.handle("get_attachment_download_target", ctx.user, ctx.vault, %{"path" => path})

  describe "get_attachment_download_target" do
    test "names the raw download URL on the API host, the size and the mime", ctx do
      Application.put_env(:engram, :host_rewrite,
        api_host: "api.engram.page",
        mcp_host: "mcp.engram.page"
      )

      {:ok, text, payload} = call(ctx, "Pics/my photo #1.png")
      scheme = URI.parse(EngramWeb.Endpoint.url()).scheme
      url = "#{scheme}://api.engram.page/api/attachments/Pics/my%20photo%20%231.png?raw=1"

      assert payload == %{
               "url" => url,
               "method" => "GET",
               "path" => "Pics/my photo #1.png",
               "vault_id" => to_string(ctx.vault.id),
               "size_bytes" => 9,
               "mime_type" => "image/png"
             }

      assert text =~ url
      assert text =~ "authorization: Bearer <the same token this MCP connection uses>"
      assert text =~ "x-vault-id: #{ctx.vault.id}"
      refute text =~ "mcp.engram.page"
      # The bytes never pass through the tool.
      refute text =~ "png-bytes"
    end

    test "the path is cleaned like every client path", ctx do
      {:ok, _, %{"path" => "Pics/my photo #1.png"}} = call(ctx, "/Pics//my photo #1.png")
    end

    test "an absent attachment is a not-found tool error", ctx do
      assert {:error, {:attachment_not_found, "Attachment not found: Pics/nope.png"}} =
               call(ctx, "Pics/nope.png")
    end

    # The route answers 410 blob_missing for a row whose verify failed, so a
    # URL for it is a dead link: the tool says so instead.
    test "a failed-verify attachment is a not-found tool error, not a URL", ctx do
      import Ecto.Query

      Engram.Repo.update_all(
        from(a in Engram.Attachments.Attachment, where: a.vault_id == ^ctx.vault.id),
        [set: [verified: false, verify_failure: :hash_mismatch]],
        skip_tenant_check: true
      )

      assert {:error, {:attachment_not_found, msg}} = call(ctx, "Pics/my photo #1.png")
      assert msg =~ "content missing"
    end

    # A pending row still gets its URL: the route answers 503 verify_pending
    # with Retry-After, which the tool text tells the agent to honour.
    test "a verify-pending attachment still gets its URL", ctx do
      import Ecto.Query

      Engram.Repo.update_all(
        from(a in Engram.Attachments.Attachment, where: a.vault_id == ^ctx.vault.id),
        [set: [verified: nil]],
        skip_tenant_check: true
      )

      assert {:ok, _, %{"url" => _}} = call(ctx, "Pics/my photo #1.png")
    end

    test "a missing path is refused", ctx do
      assert {:error, "path is required"} = call(ctx, "")
    end
  end

  describe "tool registration" do
    test "is exposed in the MCP tool list, vault-scoped, path required" do
      tool = Enum.find(Tools.list(), &(&1.name == "get_attachment_download_target"))

      assert tool, "tool is not registered in Engram.MCP.Tools.list/0"
      assert is_function(tool.handler, 3)
      assert tool.inputSchema["properties"]["vault_id"]
      assert "path" in tool.inputSchema["required"]
      assert Tools.read_only?("get_attachment_download_target")
    end
  end
end
