defmodule Engram.MCP.ToolsAliasesTest do
  use ExUnit.Case, async: true

  alias Engram.MCP.Tools

  @retired %{
    "get_note" => "read_notes",
    "get_notes" => "read_notes",
    "list_folders" => "list_folder",
    "patch_note" => "edit_note",
    "update_section" => "edit_note",
    "set_vault" => "list_vaults",
    "rename_note" => "move_item",
    "rename_folder" => "move_item",
    "move_attachment" => "move_item",
    "delete_note" => "delete_item",
    "delete_folder" => "delete_item",
    "delete_attachment" => "delete_item",
    "list_tags" => "list_properties",
    "list_fields" => "list_properties",
    "create_folder" => "create_note",
    "suggest_folder" => "create_note",
    "get_attachment_download_target" => "read_notes",
    "get_attachment_upload_target" => "upload_attachment",
    "create_upload_link" => "upload_attachment"
  }

  test "retired tools are not listed" do
    listed = Enum.map(Tools.list(), & &1.name)
    for {old, _} <- @retired, do: refute(old in listed, "#{old} is still listed")
    # 15 live tools plus two dark ones: import_chat_files (until
    # mcp_file_params) and setup_index (until mcp_vault_index).
    assert length(listed) == 17
  end

  test "retired tools still resolve through get/1 and name their replacement" do
    for {old, new} <- @retired do
      assert {:ok, tool} = Tools.get(old)
      assert tool.deprecated_for == new
    end
  end

  test "an unknown name still does not resolve" do
    assert Tools.get("no_such_tool") == :error
  end
end
