defmodule Engram.MCP.ToolsAnnotationsTest do
  # The Claude Connectors Directory and the ChatGPT Apps directory both reject a
  # server whose tools lack a `title` and the read/destructive hints. Clients also
  # use `readOnlyHint` to skip the confirmation prompt on reads.
  use ExUnit.Case, async: true

  alias Engram.MCP.Tools

  # `get_attachment_upload_target` is NOT here: it hands out the endpoint and
  # limits for a WRITE (an upload with this connection's credential), so a
  # read-only grant must neither list nor call it (#174). Its download twin is
  # here: it hands out where to READ a file, which a read grant may do.
  @read_only ~w(search fetch mention_notes get_account list_vaults read_notes get_notes set_vault search_notes list_properties list_tags list_fields
                list_folders list_folder setup_index suggest_folder get_note
                get_attachment_download_target)

  # Not purely additive (overwrites, removes, renames, moves), or a send that
  # cannot be taken back (OpenAI plugin guidelines 6.3).
  @destructive ~w(write_note edit_note patch_note update_section delete_note delete_folder
                  delete_attachment rename_note rename_folder move_attachment send_feedback
                  move_item delete_item update_frontmatter)

  test "every tool declares a title and all four hints" do
    for tool <- Tools.all_callable() do
      assert is_binary(tool.title) and tool.title != "", "#{tool.name} has no title"

      for hint <- ~w(readOnlyHint destructiveHint idempotentHint openWorldHint) do
        assert is_boolean(tool.annotations[hint]), "#{tool.name} is missing #{hint}"
      end
    end
  end

  test "read tools are read-only and nothing else is" do
    for tool <- Tools.all_callable() do
      assert tool.annotations["readOnlyHint"] == tool.name in @read_only,
             "#{tool.name} readOnlyHint is wrong"
    end
  end

  test "tools whose effect is not purely additive are marked destructive" do
    for tool <- Tools.all_callable() do
      assert tool.annotations["destructiveHint"] == tool.name in @destructive,
             "#{tool.name} destructiveHint is wrong"
    end
  end

  test "no tool reaches outside the user's own vault" do
    for tool <- Tools.all_callable() do
      refute tool.annotations["openWorldHint"], "#{tool.name} claims openWorldHint"
    end
  end
end
