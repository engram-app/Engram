defmodule Engram.MCP.ToolMeta do
  @moduledoc """
  What a tool descriptor tells the app around the model, not the model itself.
  Today: OpenAI's per-tool sign-in policy and the status line ChatGPT shows
  while a tool runs (https://developers.openai.com/plugins/llms-full.txt, "Triggering
  authentication UI" and "Tool descriptor parameters"). Other clients ignore
  the keys.
  """

  alias Engram.OAuth

  # {while it runs, once it is done}, at most 64 characters each (OpenAI's
  # limit). A call can also complete with a refusal, so the second one says the
  # call is over, not what it changed. Retired names are here because a
  # client may still be listed them. A tool missing here crashes the listing,
  # as a missing annotation does.
  @status %{
    "list_vaults" => {"Looking up your vaults…", "Checked your vaults"},
    "set_vault" => {"Checking the vault…", "Checked the vault"},
    "search" => {"Searching your notes…", "Searched your notes"},
    "fetch" => {"Reading your note…", "Finished reading"},
    "mention_notes" => {"Looking for notes…", "Looked for notes"},
    "get_account" => {"Checking the account…", "Checked the account"},
    "search_notes" => {"Searching your notes…", "Searched your notes"},
    "list_properties" => {"Looking up tags and properties…", "Checked tags and properties"},
    "list_tags" => {"Looking up your tags…", "Checked your tags"},
    "list_fields" => {"Looking up note properties…", "Checked note properties"},
    "list_folder" => {"Looking in your folders…", "Looked in your folders"},
    "list_folders" => {"Looking in your folders…", "Looked in your folders"},
    "setup_index" => {"Looking at how the folder is organized…", "Looked at the folder"},
    "suggest_folder" => {"Finding a good folder…", "Looked for a good folder"},
    "read_notes" => {"Reading your notes…", "Finished reading"},
    "get_note" => {"Reading your note…", "Finished reading"},
    "get_notes" => {"Reading your notes…", "Finished reading"},
    "create_note" => {"Creating a note…", "Finished creating the note"},
    "create_folder" => {"Creating a folder…", "Finished creating the folder"},
    "write_note" => {"Writing the note…", "Finished writing the note"},
    "append_to_note" => {"Adding to the note…", "Finished adding to the note"},
    "edit_note" => {"Editing the note…", "Finished editing the note"},
    "patch_note" => {"Editing the note…", "Finished editing the note"},
    "update_section" => {"Editing the note…", "Finished editing the note"},
    "update_frontmatter" => {"Updating note properties…", "Finished updating properties"},
    "move_item" => {"Moving items…", "Finished moving items"},
    "rename_note" => {"Renaming the note…", "Finished renaming the note"},
    "rename_folder" => {"Renaming the folder…", "Finished renaming the folder"},
    "move_attachment" => {"Moving the file…", "Finished moving the file"},
    "delete_item" => {"Moving items to trash…", "Finished moving items to trash"},
    "delete_note" => {"Moving the note to trash…", "Finished moving to trash"},
    "delete_folder" => {"Moving the folder to trash…", "Finished moving to trash"},
    "delete_attachment" => {"Moving the file to trash…", "Finished moving to trash"},
    "restore_deleted" => {"Restoring from trash…", "Finished restoring"},
    "upload_attachment" => {"Preparing the upload…", "Finished preparing the upload"},
    "create_upload_link" => {"Preparing the upload…", "Finished preparing the upload"},
    "get_attachment_upload_target" => {"Preparing the upload…", "Finished preparing the upload"},
    "get_attachment_download_target" => {"Finding the file…", "Finished looking for the file"},
    "import_chat_files" => {"Saving files to your vault…", "Finished saving files"},
    "send_feedback" => {"Sending feedback…", "Finished sending feedback"}
  }

  @doc """
  The descriptor keys for tool `name`, with `own` (the tool's own `_meta`)
  kept. `_meta` repeats `securitySchemes` for clients that read only `_meta`.

  Every tool declares the full scope, the one our 401 asks for, read tools
  too: a client may request only what one tool declares, and a grant asked for
  as `mcp:read` can never be widened to write. Read only stays the user's
  choice on the consent page.
  """
  @spec descriptor(String.t(), map()) :: map()
  def descriptor(name, own \\ %{}) do
    {invoking, invoked} = Map.fetch!(@status, name)
    schemes = [%{"type" => "oauth2", "scopes" => [OAuth.write_scope()]}]

    %{
      "securitySchemes" => schemes,
      "_meta" =>
        Map.merge(own, %{
          "securitySchemes" => schemes,
          "openai/toolInvocation/invoking" => invoking,
          "openai/toolInvocation/invoked" => invoked
        })
    }
  end
end
