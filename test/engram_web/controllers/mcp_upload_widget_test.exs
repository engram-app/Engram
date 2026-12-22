defmodule EngramWeb.McpUploadWidgetTest do
  @moduledoc """
  The MCP Apps upload widget (spec 2026-12-18 sections 6.1, 6.3, 10 and 11,
  phase P3): dark behind `mcp_upload_widget`, which also requires
  `mcp_upload_links` (`UploadLinks.enabled?(:widget)`). Off, the tool has no
  `_meta.ui`, its result carries no token for a view, and `resources/read`
  refuses `ui://`. The link token never reaches the resource HTML or a log.
  """
  use EngramWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Attachments.UploadLinks
  alias Engram.ServiceConfig

  @uri "ui://engram/upload"
  @mime "text/html;profile=mcp-app"

  setup :authed_api_conn

  setup %{user: user} do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:mcp_upload_links, true)
    ServiceConfig.put_override(:mcp_upload_widget, true)
    insert(:subscription, user: user, tier: "pro", status: "active")

    # A stand-in for the built widget (the real one comes from the frontend
    # build, absent in the test env).
    dir = Path.join(System.tmp_dir!(), "mcp-app-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    html = Path.join(dir, "upload.html")

    File.write!(
      html,
      ~s(<!doctype html><meta name="engram-api-base" content="__ENGRAM_API_BASE__"><main></main>)
    )

    previous = Application.fetch_env(:engram, :mcp_upload_widget_html)
    Application.put_env(:engram, :mcp_upload_widget_html, html)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:engram, :mcp_upload_widget_html, v)
        :error -> Application.delete_env(:engram, :mcp_upload_widget_html)
      end

      File.rm_rf!(dir)
    end)

    :ok
  end

  defp rpc(conn, method, params \\ %{}) do
    conn
    |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => params
    })
    |> json_response(200)
  end

  defp upload_tool(conn) do
    conn
    |> rpc("tools/list")
    |> get_in(["result", "tools"])
    |> Enum.find(&(&1["name"] == "create_upload_link"))
  end

  defp mint(conn) do
    conn |> call_tool("create_upload_link", %{"folder" => "Inbox"}) |> json_response(200)
  end

  describe "flags" do
    test "the widget needs both flags" do
      assert UploadLinks.enabled?(:widget)

      ServiceConfig.put_override(:mcp_upload_links, false)
      refute UploadLinks.enabled?(:widget)

      ServiceConfig.put_override(:mcp_upload_links, true)
      ServiceConfig.put_override(:mcp_upload_widget, false)
      refute UploadLinks.enabled?(:widget)
      assert UploadLinks.enabled?(:links)
    end
  end

  describe "widget on" do
    test "the tool declares the ui resource and tells the model to call it directly",
         %{conn: conn} do
      tool = upload_tool(conn)
      assert tool["_meta"]["ui"]["resourceUri"] == @uri
      # Least friction: the model offers the inline uploader without asking.
      assert tool["description"] =~ "without asking"
    end

    test "the result hands the view the token in _meta, the same one as the url",
         %{conn: conn} do
      result = mint(conn)["result"]
      refute result["isError"]
      [_, token] = String.split(result["structuredContent"]["url"], "#", parts: 2)
      assert result["_meta"]["engram.page/upload_link"] == token
    end

    test "resources/read returns the widget with its mime type and CSP", %{conn: conn} do
      [content] = rpc(conn, "resources/read", %{"uri" => @uri})["result"]["contents"]

      assert content["uri"] == @uri
      assert content["mimeType"] == @mime
      assert content["text"] =~ "<main>"
      assert content["_meta"]["openai/widgetDomain"] == EngramWeb.FrontendUrl.base()
      # Claude refuses to render a view whose `ui.domain` is not its own host.
      refute Map.has_key?(content["_meta"]["ui"], "domain")
      domains = content["_meta"]["ui"]["csp"]["connectDomains"]
      assert EngramWeb.ApiUrl.base() in domains
      assert Enum.all?(domains, &String.match?(&1, ~r{\Ahttps?://[^/]+\z}))
      # The page learns its API from the server, not from a host.
      assert content["text"] =~ ~s(content="#{EngramWeb.ApiUrl.client_base()}")
      refute content["text"] =~ "__ENGRAM_API_BASE__"
    end

    # The real build inlines widget-main.tsx, whose own check against the
    # placeholder (`apiBase !== "__ENGRAM_API_BASE__"`) survives minifying.
    # Filling that literal too turns the check into `base !== base`, the API
    # base is never set, and every call goes to the host's sandbox origin.
    test "only the meta tag is filled, never the bundle's own placeholder literal",
         %{conn: conn} do
      dir = Path.join(System.tmp_dir!(), "mcp-app-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      html = Path.join(dir, "upload.html")
      script = ~s[<script type="module">if(t&&t!=="__ENGRAM_API_BASE__")s(t);</script>]

      File.write!(
        html,
        ~s(<!doctype html><meta name="engram-api-base" content="__ENGRAM_API_BASE__">) <>
          script <> "<main></main>"
      )

      Application.put_env(:engram, :mcp_upload_widget_html, html)
      on_exit(fn -> File.rm_rf!(dir) end)

      [content] = rpc(conn, "resources/read", %{"uri" => @uri})["result"]["contents"]

      assert content["text"] =~ ~s(content="#{EngramWeb.ApiUrl.client_base()}")
      assert content["text"] =~ script
    end

    # The page probes the store's CORS before it spends the single-use token
    # (an S3 CORS failure after redeem would leave a dead link). Presigned
    # URLs are path style, and S3 applies a bucket's CORS rules only to
    # requests under that bucket's path: a probe of the bare endpoint origin
    # gets a 403 preflight with no CORS headers, so it would always fail.
    # The page needs the bucket root, from config like the API base.
    test "the storage probe meta is filled with the presigned bucket root",
         %{conn: conn} do
      prior = Application.get_env(:engram, :storage)
      on_exit(fn -> Application.put_env(:engram, :storage, prior) end)
      prior_bucket = Application.get_env(:engram, :storage_bucket)
      on_exit(fn -> Application.put_env(:engram, :storage_bucket, prior_bucket) end)
      Application.put_env(:engram, :storage_bucket, "probe-bucket")

      dir = Path.join(System.tmp_dir!(), "mcp-app-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      html = Path.join(dir, "upload.html")
      script = ~s[<script type="module">if(o!=="__ENGRAM_STORAGE_PROBE__")p(o);</script>]

      File.write!(
        html,
        ~s(<!doctype html><meta name="engram-api-base" content="__ENGRAM_API_BASE__">) <>
          ~s(<meta name="engram-storage-probe" content="__ENGRAM_STORAGE_PROBE__">) <>
          script <> "<main></main>"
      )

      Application.put_env(:engram, :mcp_upload_widget_html, html)
      on_exit(fn -> File.rm_rf!(dir) end)

      Application.put_env(:engram, :storage, Engram.Storage.S3)
      [s3] = rpc(conn, "resources/read", %{"uri" => @uri})["result"]["contents"]
      origin = Engram.Storage.S3.presign_origin()
      assert s3["text"] =~ ~s(name="engram-storage-probe" content="#{origin}/probe-bucket/")
      assert s3["text"] =~ script

      # A store without presigned URLs: empty, so the page has nothing to probe.
      Application.put_env(:engram, :storage, Engram.Storage.InMemory)
      [db] = rpc(conn, "resources/read", %{"uri" => @uri})["result"]["contents"]
      assert db["text"] =~ ~s(name="engram-storage-probe" content="")
    end

    test "resources/list carries the widget entry", %{conn: conn} do
      resources = rpc(conn, "resources/list")["result"]["resources"]
      assert Enum.any?(resources, &(&1["uri"] == @uri and &1["mimeType"] == @mime))
    end

    test "the link token never appears in the resource HTML or in logs", %{conn: conn} do
      log =
        capture_log([level: :debug], fn ->
          result = mint(conn)["result"]
          send(self(), {:token, result["_meta"]["engram.page/upload_link"]})

          [content] = rpc(recycle(conn), "resources/read", %{"uri" => @uri})["result"]["contents"]
          send(self(), {:html, content["text"]})
        end)

      assert_received {:token, "eup_" <> _ = token}
      assert_received {:html, html}
      refute html =~ token
      refute log =~ token
    end
  end

  describe "widget off" do
    setup do
      ServiceConfig.put_override(:mcp_upload_widget, false)
      :ok
    end

    test "no _meta.ui on the tool and no token in the result _meta", %{conn: conn} do
      tool = upload_tool(conn)
      assert tool
      refute Map.has_key?(tool, "_meta")

      result = mint(recycle(conn))["result"]
      refute result["isError"]
      refute get_in(result, ["_meta", "engram.page/upload_link"])
    end

    test "resources/read refuses ui:// and resources/list leaves it out", %{conn: conn} do
      body = rpc(conn, "resources/read", %{"uri" => @uri})
      assert body["error"]["code"] == -32_002
      refute body["result"]

      resources = rpc(recycle(conn), "resources/list")["result"]["resources"]
      refute Enum.any?(resources, &(&1["uri"] == @uri))
    end

    test "widget flag on with the links flag off is still all off", %{conn: conn} do
      ServiceConfig.put_override(:mcp_upload_widget, true)
      ServiceConfig.put_override(:mcp_upload_links, false)

      refute upload_tool(conn)
      assert rpc(recycle(conn), "resources/read", %{"uri" => @uri})["error"]["code"] == -32_002
      resources = rpc(recycle(conn), "resources/list")["result"]["resources"]
      refute Enum.any?(resources, &(&1["uri"] == @uri))
    end
  end

  test "an unknown ui:// resource is not found", %{conn: conn} do
    body = rpc(conn, "resources/read", %{"uri" => "ui://engram/other"})
    assert body["error"]["code"] == -32_002
  end
end
