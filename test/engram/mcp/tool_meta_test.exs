defmodule Engram.MCP.ToolMetaTest do
  @moduledoc """
  What each tool descriptor tells an app's own UI (OpenAI "Tool descriptor
  parameters" and "Triggering authentication UI"). That a declared scope is
  the one the server really enforces is proven in `EngramWeb.McpReadScopeTest`.
  """
  use ExUnit.Case, async: true

  alias Engram.MCP.ToolMeta
  alias Engram.MCP.Tools

  defp wire, do: Tools.wire_list(fn _name -> true end)

  test "every listed tool declares one oauth2 scope we grant, mirrored in _meta" do
    for t <- wire() do
      assert [%{"type" => "oauth2", "scopes" => [scope]}] = t["securitySchemes"], t["name"]
      assert scope in Engram.OAuth.scopes_supported()
      assert t["_meta"]["securitySchemes"] == t["securitySchemes"]
    end
  end

  test "a tool that writes vault data asks for mcp, any other for mcp:read" do
    for t <- Tools.all_callable() do
      want = if Tools.writes_vault?(t.name), do: "mcp", else: "mcp:read"
      meta = ToolMeta.descriptor(t.name, Tools.writes_vault?(t.name))
      assert [%{"scopes" => [^want]}] = meta["securitySchemes"], t.name
    end
  end

  # Retired names too: they are listed again for a client that still needs them.
  test "every tool has short plain status text for before and after the call" do
    for t <- Tools.all_callable() do
      meta = ToolMeta.descriptor(t.name, true)["_meta"]
      invoking = meta["openai/toolInvocation/invoking"]
      invoked = meta["openai/toolInvocation/invoked"]

      for text <- [invoking, invoked] do
        assert String.length(text) in 1..64, "#{t.name}: #{text}"

        refute text =~ ~r/_|\b(MCP|API|OAuth|YAML|JSON|frontmatter|vault_id)\b/,
               "#{t.name}: #{text}"
      end

      assert invoking != invoked
    end
  end

  test "the added keys sit beside a tool's own _meta, never replace it" do
    tool = Enum.find(wire(), &(&1["name"] == "import_chat_files"))

    assert tool["_meta"] |> Map.keys() |> Enum.sort() == [
             "openai/fileParams",
             "openai/toolInvocation/invoked",
             "openai/toolInvocation/invoking",
             "securitySchemes"
           ]
  end
end
