defmodule Engram.MCP.ToolsWireListTest do
  # Not async: the file-import tools also need a staging bucket, an
  # application env value this module sets.
  use EngramWeb.ConnCase, async: false

  alias Engram.MCP.Tools

  test "a dark tool is unlisted while its flag is off, and never in the snapshot" do
    names = Enum.map(Tools.wire_list(), & &1["name"])
    refute "import_chat_files" in names

    snapshot = Tools.wire_list(&(not Tools.dark?(&1)))
    refute "import_chat_files" in Enum.map(snapshot, & &1["name"])
    assert length(snapshot) == 15
  end

  test "wire_list renders every tool in the catalog with string keys and no handler" do
    # Accept every name: some tools are listed only behind a flag.
    wire = Tools.wire_list(fn _name -> true end)

    assert length(wire) == length(Tools.list())

    for t <- wire do
      allowed =
        ~w(name title description inputSchema annotations outputSchema securitySchemes _meta)

      assert Map.keys(t) -- allowed == []

      # Any other `_meta` key belongs to one tool (`openai/fileParams`).
      common = ~w(securitySchemes openai/toolInvocation/invoking openai/toolInvocation/invoked)
      own = if t["name"] == "import_chat_files", do: ["openai/fileParams"], else: []
      assert Map.keys(t["_meta"]) -- common == own

      assert is_binary(t["name"]) and is_binary(t["description"])
      refute Map.has_key?(t, "handler")
    end
  end

  test "the file-import tools are dark behind mcp_file_params and a staging bucket" do
    # On by default, and it alone would make chatgpt_extras?/0 true.
    Engram.ServiceConfig.put_override(:mcp_chatgpt_old_tools, false)
    names = fn -> Enum.map(Tools.wire_chatgpt(), & &1["name"]) end
    Engram.ServiceConfig.put_override(:direct_attachments, true)
    Engram.ServiceConfig.put_override(:mcp_upload_links, true)
    with_staging_bucket()
    with_file_hosts(["files.oaiusercontent.com"])
    refute "import_chat_files" in names.()

    Engram.ServiceConfig.put_override(:mcp_file_params, true)
    assert "import_chat_files" in names.()
    assert Tools.chatgpt_extras?()

    # No other app can fill `files`, so none is offered the tool.
    refute "import_chat_files" in Enum.map(Tools.wire_list(), & &1["name"])

    # ChatGPT is told which argument to fill with the chat's files.
    tool = Enum.find(Tools.wire_chatgpt(), &(&1["name"] == "import_chat_files"))
    assert tool["_meta"]["openai/fileParams"] == ["files"]
    assert tool["inputSchema"]["properties"]["files"]["maxItems"] == 20

    # Without a staging bucket the import is off whatever the flags say.
    Application.put_env(:engram, :storage_staging_bucket, nil)
    refute "import_chat_files" in names.()
    refute Tools.chatgpt_extras?()

    snapshot = Tools.wire_list(&(not Tools.dark?(&1)))
    refute "import_chat_files" in Enum.map(snapshot, & &1["name"])
  end

  test "no tool text compares plans or pitches an upgrade" do
    # The Anthropic and OpenAI directories bar tools that promote a product.
    # The whole tool, so schema text counts too.
    for t <- Tools.wire_list(fn _name -> true end) do
      text = Jason.encode!(t)
      refute text =~ ~r/\b(Free|Starter|Pro) (plan|tier)s?\b|\bon (Free|Starter|Pro)\b/, t["name"]

      refute text =~ ~r/\b(paid (plans?|tiers?)|upgrade (your|to)|settings\/billing)\b/i,
             t["name"]
    end
  end

  # OpenAI's own example ("Define file inputs"), key for key.
  @openai_file %{
    "type" => "object",
    "properties" => %{
      "download_url" => %{"type" => "string"},
      "file_id" => %{"type" => "string"},
      "mime_type" => %{"type" => "string"},
      "file_name" => %{"type" => "string"}
    },
    "required" => ["download_url", "file_id"],
    "additionalProperties" => false
  }

  test "every ChatGPT file param declares OpenAI's file object, key for key" do
    tools =
      Enum.filter(
        Tools.wire_list(fn _name -> true end),
        &(&1["_meta"]["openai/fileParams"] != nil)
      )

    assert Enum.map(tools, & &1["name"]) == ["import_chat_files"]

    for %{"inputSchema" => schema} = tool <- tools,
        param <- tool["_meta"]["openai/fileParams"] do
      assert param in schema["required"]

      # `==`, not a match: a map pattern would let an added key through.
      assert %{"type" => "array", "items" => item} = schema["properties"][param]
      assert item == @openai_file
    end
  end

  test "the import is listed with no extra hosts configured, and with them" do
    names = fn -> Enum.map(Tools.wire_chatgpt(), & &1["name"]) end
    Engram.ServiceConfig.put_override(:direct_attachments, true)
    Engram.ServiceConfig.put_override(:mcp_upload_links, true)
    Engram.ServiceConfig.put_override(:mcp_file_params, true)
    with_staging_bucket()

    with_file_hosts([])
    assert "import_chat_files" in names.()

    Application.put_env(:engram, :openai_file_hosts, ["files.oaiusercontent.com"])
    assert "import_chat_files" in names.()
  end

  defp with_file_hosts(hosts) do
    prev = Application.get_env(:engram, :openai_file_hosts)
    Application.put_env(:engram, :openai_file_hosts, hosts)
    on_exit(fn -> Application.put_env(:engram, :openai_file_hosts, prev) end)
  end

  defp with_staging_bucket do
    prev = Application.get_env(:engram, :storage_staging_bucket)
    Application.put_env(:engram, :storage_staging_bucket, "engram-test-upload-staging")
    on_exit(fn -> Application.put_env(:engram, :storage_staging_bucket, prev) end)
  end

  # An undeclared key survives dispatch as a `hidden_params` back-compat
  # alias (edit_note's old_text/new_text), but a client reading only the
  # advertised schema has no way to know that — and no reason to guess it.
  # `additionalProperties: false` tells such a client up front that any key
  # not listed in `properties` will be rejected, without advertising the
  # hidden ones themselves.
  test "wire_list/0 sets additionalProperties: false on every tool's inputSchema" do
    for t <- Tools.wire_list() do
      assert t["inputSchema"]["additionalProperties"] == false,
             "#{t["name"]} inputSchema is missing additionalProperties: false"
    end
  end

  describe "against the live endpoint" do
    setup :authed_api_conn

    test "wire_list/0 is byte-for-byte what tools/list serves", %{conn: conn} do
      conn =
        post(conn, "/api/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

      served = json_response(conn, 200)["result"]["tools"]
      assert served == Tools.wire_list() |> Jason.encode!() |> Jason.decode!()
    end
  end
end
