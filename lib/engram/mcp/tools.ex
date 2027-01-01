defmodule Engram.MCP.Tools do
  @moduledoc """
  MCP tool definitions — name, description, inputSchema, handler.
  Each tool maps to a handler function in Engram.MCP.Handlers.
  """

  alias Engram.MCP.{
    BulkProperties,
    Citations,
    Handlers,
    Items,
    Mentions,
    Profile,
    ToolMeta,
    VaultIndex
  }

  # `outputSchema` is OPTIONAL and added per-tool (#1660). Declaring it is a
  # promise: a tool that advertises one MUST return `structuredContent` on
  # success, so the two are added together or not at all. Handlers signal it by
  # returning the 3-tuple; `run_tool_handler/4` is the only place that cares.
  @type tool_def :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:inputSchema) => map(),
          optional(:title) => String.t(),
          optional(:annotations) => map(),
          optional(:outputSchema) => map(),
          optional(:deprecated_for) => String.t(),
          # Argument keys a handler reads that are deliberately NOT declared in
          # inputSchema (an undocumented back-compat alias for a declared key),
          # so the dispatch-level unknown-argument check in mcp_controller.ex
          # must still let them through. See edit_note's old_text/new_text.
          optional(:hidden_params) => [String.t()],
          # `%{"path" => "paths"}`: a required argument another one stands in for.
          optional(:instead_of) => %{String.t() => String.t()},
          # Arguments that exist only while a flag is on, with their schemas:
          # refused as unknown while it is off, checked like any other while on.
          # Here and not in inputSchema, which the published snapshot reads.
          optional(:gated_params) => {(-> boolean()), %{String.t() => map()}},
          required(:handler) => (map(), map(), map() ->
                                   {:ok, String.t()}
                                   | {:ok, String.t(), map()}
                                   | {:error, String.t()})
        }

  @properties_param %{
    "type" => "array",
    "items" => %{"type" => "string"},
    "description" => "Which to show"
  }

  @bulk_params %{
    "paths" => %{"type" => "array", "items" => %{"type" => "string"}},
    "preview_id" => %{"type" => "string", "description" => "Applies that preview"}
  }

  @doc "The arguments `tool` takes now: its declared ones and those of a flag that is on."
  @spec params(tool_def()) :: %{String.t() => map()}
  def params(tool) do
    declared = tool.inputSchema["properties"] || %{}

    case tool[:gated_params] do
      {on?, gated} -> if on?.(), do: Map.merge(declared, gated), else: declared
      nil -> declared
    end
  end

  # Tools that do NOT operate on a single vault's contents, so they take no
  # `vault_id`: `list_vaults` spans all of them and `set_vault` has its own.
  # `search` spans them too, and `fetch`'s id names its vault.
  @vault_scoping_exempt ~w(list_vaults set_vault send_feedback search fetch
                          mention_notes get_account)

  # MCP is stateless HTTP JSON-RPC: there is no session to hold an "active vault"
  # between tool calls, so every vault-scoped tool advertises an optional
  # `vault_id`. Injected here (not hand-written per tool) so new tools inherit it.
  # Deliberately NOT `"format" => "uuid"`: the field accepts a vault NAME too,
  # and advertising a uuid format makes strict clients reject a valid name
  # before it ever reaches us.
  # An optional write guard, on every tool that changes part of a note.
  @edit_base_hash_prop %{
    "type" => "string",
    "description" => "content_hash from read_notes: refuse if the note changed since"
  }

  @vault_id_property %{
    "type" => "string",
    "description" => "Vault name or ID. Required if you have several."
  }

  # The window depends on the plan (#609), and tools/list is not per user:
  # each delete's result carries the caller's own `restorable_until`.
  @trash_window "restorable with restore_deleted for a limited time (the result says until when)."

  @undo_properties %{
    "delete_op_id" => %{
      "type" => ["string", "null"],
      "description" =>
        "Pass to restore_deleted to undo this call; null when nothing was removed or it " <>
          "cannot be restored"
    },
    "restorable_until" => %{
      "type" => ["string", "null"],
      "description" =>
        "ISO 8601 time this delete stops being restorable on your current plan; a plan " <>
          "change moves it"
    }
  }

  # Every tool whose success queues an embed returns these, through
  # `Handlers.with_index_delay/2` (#2294): the note writes and restore_deleted.
  # rename_note and rename_folder only re-path existing points, so they do not.
  @index_delay_properties %{
    "search_indexing_starts_in_seconds" => %{
      "type" => "integer",
      "description" =>
        "At least this many seconds until indexing starts; search can lag further. " <>
          "Use read_notes to read the note until search finds it"
    },
    "search_note" => %{
      "type" => "string",
      "description" => "When search will see this change; use read_notes until then"
    }
  }

  # MCP tool annotations, keyed by tool name. The Claude and ChatGPT app
  # directories reject a server without them, and clients use `readOnlyHint` to
  # skip the confirmation prompt. `destructive` = any write that is not purely
  # additive (it overwrites, removes, renames or moves) or a send that cannot
  # be taken back: OpenAI's plugin guidelines 6.3, where being undoable does
  # not make a write non-destructive. No tool is `openWorldHint`: every one stays inside the
  # caller's own vaults, or (`send_feedback`) reaches only the Engram team.
  # A tool missing here crashes `list/0`, which is the point.
  # Each value: {title, readOnlyHint, destructiveHint, idempotentHint}.
  @annotations %{
    "list_vaults" => {"List Vaults", true, false, true},
    "search" => {"Search", true, false, true},
    "fetch" => {"Fetch Note", true, false, true},
    "mention_notes" => {"Mention Notes", true, false, true},
    "get_account" => {"Get Account", true, false, true},
    "send_feedback" => {"Send Feedback", false, true, false},
    "set_vault" => {"Check Vault", true, false, true},
    "search_notes" => {"Search Notes", true, false, true},
    "list_properties" => {"List Properties", true, false, true},
    "update_frontmatter" => {"Update Frontmatter", false, true, true},
    "list_tags" => {"List Tags", true, false, true},
    "list_fields" => {"List Fields", true, false, true},
    "list_folders" => {"List Folders", true, false, true},
    "list_folder" => {"List Folder Contents", true, false, true},
    "setup_index" => {"Set Up Folder Index", true, false, true},
    "create_folder" => {"Create Folder", false, false, true},
    "suggest_folder" => {"Suggest Folder", true, false, true},
    "get_note" => {"Read Note", true, false, true},
    "read_notes" => {"Read Notes", true, false, true},
    "get_notes" => {"Read Notes", true, false, true},
    "create_note" => {"Create Note", false, false, false},
    "write_note" => {"Write Note", false, true, true},
    "append_to_note" => {"Append to Note", false, false, false},
    "edit_note" => {"Edit Note", false, true, false},
    "patch_note" => {"Find and Replace in Note", false, true, false},
    "update_section" => {"Replace Note Section", false, true, true},
    "move_item" => {"Move or Rename", false, true, false},
    "delete_item" => {"Delete", false, true, true},
    "rename_note" => {"Rename Note", false, true, false},
    "rename_folder" => {"Rename Folder", false, true, false},
    "delete_note" => {"Delete Note", false, true, true},
    "delete_folder" => {"Delete Folder", false, true, true},
    "move_attachment" => {"Move Attachment", false, true, false},
    "delete_attachment" => {"Delete Attachment", false, true, true},
    # Undoes a delete; brings back only what that delete removed, and a repeat
    # restores nothing more. Writes vault data, so not read-only.
    "restore_deleted" => {"Restore Deleted", false, false, true},
    # Not read-only: it hands out where to UPLOAD with this credential (#174).
    "get_attachment_upload_target" => {"Get Attachment Upload Target", false, false, true},
    # Read-only: it hands out where to READ a file with this credential, and
    # that route (`GET /api/attachments/*path`) is a read, open to mcp:read.
    "get_attachment_download_target" => {"Get Attachment Download Target", true, false, true},
    # Not read-only: it hands out a one-time link that writes files into the
    # vault (spec 2026-12-18 section 4.2), so read-only grants and vaults
    # are refused it. Not idempotent: each call mints a new link.
    "upload_attachment" => {"Upload Attachment", false, false, false},
    "create_upload_link" => {"Create Upload Link", false, false, false},
    # Not read-only: it imports the chat's files into the vault (spec
    # 2026-12-18 section 7). Idempotent: the same files again report the
    # first import's status instead of importing twice; never overwrites.
    "import_chat_files" => {"Import Chat Files", false, false, true}
  }

  @doc "Whether `name` is a tool annotated `readOnlyHint`. Unknown names are not."
  @spec read_only?(term()) :: boolean()
  def read_only?(name), do: match?({_, true, _, _}, Map.get(@annotations, name))

  # Not `readOnlyHint` (they send something, so a client should confirm), but
  # they change no note, folder, attachment or vault: `send_feedback` reaches
  # the Engram team. A separate list rather than a reading of the annotation,
  # because the annotation answers "should the client ask first?" and the
  # access gates ask "does this write vault data?".
  @writes_no_vault_data ~w(send_feedback)

  @doc """
  Whether `name` writes vault data (notes, folders, attachments, or hands
  out where to upload them). What every write gate asks: a read-only grant
  or vault, and an API key whose plan lacks API write, may call only tools
  for which this is false. Unknown names are writes (fail closed).
  """
  @spec writes_vault?(term()) :: boolean()
  def writes_vault?(name), do: not read_only?(name) and name not in @writes_no_vault_data

  @spec list() :: [tool_def()]
  def list do
    [
      list_vaults_def(),
      search_notes_def(),
      list_properties_def(),
      list_folder_def(),
      setup_index_def(),
      read_notes_def(),
      create_note_def(),
      write_note_def(),
      append_to_note_def(),
      edit_note_def(),
      update_frontmatter_def(),
      move_item_def(),
      delete_item_def(),
      restore_deleted_def(),
      upload_attachment_def(),
      import_chat_files_def(),
      send_feedback_def()
    ]
    |> Enum.map(&(&1 |> with_vault_id() |> with_annotations()))
  end

  # Retired tool names that stay CALLABLE (clients cache tools/list and our own
  # skills call them by name) but are no longer listed. Each keeps its old
  # handler and schemas, so an old call behaves exactly as before. Remove an
  # alias only after 60 days AND 30 consecutive days of zero calls:
  #   sum by (tool) (increase(engram_prom_ex_mcp_tool_total{env="prod",tool="<old>"}[30d]))
  # get_notes needs only the 30 days of zero calls, no 60-day minimum (Todd,
  # 2026-12-23).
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

  @spec aliases() :: [tool_def()]
  def aliases do
    [
      get_note_def(),
      get_notes_def(),
      list_folders_def(),
      patch_note_def(),
      update_section_def(),
      set_vault_def(),
      rename_note_def(),
      rename_folder_def(),
      move_attachment_def(),
      delete_note_def(),
      delete_folder_def(),
      delete_attachment_def(),
      list_tags_def(),
      list_fields_def(),
      create_folder_def(),
      suggest_folder_def(),
      get_attachment_download_target_def(),
      get_attachment_upload_target_def(),
      create_upload_link_def()
    ]
    |> Enum.map(fn tool ->
      tool = tool |> with_vault_id() |> with_annotations()
      Map.put(tool, :deprecated_for, Map.fetch!(@retired, tool.name))
    end)
  end

  @spec all_callable() :: [tool_def()]
  def all_callable, do: list() ++ citations() ++ mentions() ++ profile() ++ aliases()

  # In a shape OpenAI fixed (`Engram.MCP.Citations`), and never in `list/0`:
  # every other client has search_notes and read_notes.
  defp citations,
    do: Enum.map([search_def(), fetch_def()], &(&1 |> with_vault_id() |> with_annotations()))

  # What ChatGPT's own screens call (the @ picker, the account list). Never in
  # `list/0`: no other client has a use for them.
  defp mentions, do: Enum.map([mention_notes_def()], &with_annotations/1)
  defp profile, do: Enum.map([get_account_def()], &with_annotations/1)

  # Its text tells the model to call it at once, and no other app can fill its
  # `files`. A directory review of another app fails on both.
  @chat_files "import_chat_files"

  @doc """
  The exact `tools/list` payload: what `McpController` serves and what
  `mix engram.mcp.tools_json` snapshots for TDQS. One function so the two
  cannot drift. Without `import_chat_files`, which only ChatGPT can fill:
  see `wire_chatgpt/0`.
  """
  @spec wire_list() :: [map()]
  def wire_list do
    tools = wire_list(&(&1 != @chat_files and listed?(&1)))
    tools = if Engram.MCP.Images.enabled?(), do: Enum.map(tools, &says_images/1), else: tools

    tools =
      if VaultIndex.enabled?(),
        do: Enum.map(tools, &(&1 |> says_index() |> short_vault_id())),
        else: tools

    if BulkProperties.enabled?(), do: Enum.map(tools, &says_bulk/1), else: tools
  end

  defp says_bulk(%{"name" => "update_frontmatter"} = tool) do
    tool
    |> Map.put(
      "description",
      "Change the frontmatter (Obsidian properties, tags included) of one note, or of up to " <>
        "20 with paths: the first call only previews. Name each property once, in set, " <>
        "unset, add or remove. Tags in the body are not changed."
    )
    |> update_in(
      ["inputSchema", "properties"],
      &Map.merge(&1, @bulk_params)
    )
    |> put_in(["inputSchema", "properties", "remove", "description"], "Values to take out")
    |> put_in(
      ["inputSchema", "properties", "base_hash", "description"],
      "read_notes content_hash"
    )
    |> put_in(["inputSchema", "required"], [])
    |> update_in(
      ["outputSchema", "properties"],
      &Map.merge(&1, %{
        "preview_id" => %{"type" => "string"},
        "results" => %{"type" => "array"},
        "next" => %{"type" => "string"}
      })
    )
    |> put_in(["outputSchema", "required"], [])
  end

  defp says_bulk(tool), do: tool

  # On every vault tool, so the shorter form makes room for `properties`.
  defp short_vault_id(%{"inputSchema" => %{"properties" => %{"vault_id" => _}}} = tool),
    do:
      update_in(
        tool,
        ["inputSchema", "properties", "vault_id", "description"],
        &String.replace(
          &1,
          "Vault name or ID. Required if you have several.",
          "Name or ID. Required if several."
        )
      )

  defp short_vault_id(tool), do: tool

  # Here, not in the definition: the published snapshot cannot read a flag.
  defp says_images(%{"name" => "read_notes"} = tool),
    do: Map.update!(tool, "description", &(&1 <> " One image path alone also shows the picture."))

  defp says_images(tool), do: tool

  # The model-facing text is at its limit, so each line replaces one that
  # another tool's description repeats.
  defp says_index(%{"name" => "list_vaults"} = tool) do
    tool
    |> Map.put(
      "description",
      "List the vaults this connection can use and what each is for. " <>
        "Other tools take a name or ID as vault_id."
    )
    |> put_in(
      ["outputSchema", "properties", "vaults", "items", "properties", "purpose"],
      %{"type" => "string"}
    )
  end

  defp says_index(%{"name" => "list_folder"} = tool) do
    tool
    |> Map.put(
      "description",
      "List the notes, attachments and subfolders directly in one folder, after its index. " <>
        "With recursive, also every folder below it, with note counts."
    )
    |> update_in(["outputSchema", "properties"], fn properties ->
      properties
      |> put_in(["next_cursor", "description"], "Pass as cursor for the next page")
      |> put_in(["truncated", "description"], "More pages remain")
    end)
    |> put_shown_properties("notes")
    |> put_index_schema()
  end

  defp says_index(%{"name" => name} = tool)
       when name in ~w(create_note write_note),
       do: tool |> without_repeats() |> put_index_schema() |> put_new_properties_schema()

  defp says_index(%{"name" => "append_to_note"} = tool),
    do: tool |> without_repeats() |> put_index_schema()

  defp says_index(%{"name" => "update_frontmatter"} = tool), do: put_new_properties_schema(tool)

  defp says_index(%{"name" => "search_notes"} = tool) do
    tool
    |> put_shown_properties("results")
    |> update_in(["inputSchema", "properties", "fields"], fn fields ->
      fields
      |> Map.update!(
        "description",
        &String.replace(&1, " list_p", " missing: no filterable value. list_p")
      )
      |> update_in(["items", "properties", "op", "enum"], &(&1 ++ ["missing"]))
      |> put_in(["items", "required"], ["key"])
    end)
  end

  defp says_index(tool), do: without_repeats(tool)

  defp put_shown_properties(tool, list) do
    tool
    |> put_in(["inputSchema", "properties", "properties"], @properties_param)
    |> put_in(
      ["outputSchema", "properties", list, "items", "properties", "properties"],
      %{"type" => "object"}
    )
  end

  # What another tool's description also says: the room for `setup_index`.
  @repeats %{
    "read_notes" => {" A reply that did not fit gives a next_cursor.", ""},
    "write_note" => {" create_note takes a title and can pick the folder.", ""},
    "append_to_note" => {" To change existing text use edit_note or write_note.", ""},
    "edit_note" =>
      {"For the whole note use write_note, to add at the end append_to_note, for properties " <>
         "update_frontmatter.", "For properties use update_frontmatter."},
    "list_properties" =>
      {"Use it to see what topics exist, or to get exact names and values for the tags and " <>
         "fields filters of search_notes.",
       "Use it for the tags and fields filters of search_notes."},
    # Said by `idempotentHint` and in the reply.
    "delete_item" => {" A path that holds nothing succeeds with deleted: false.", ""},
    "restore_deleted" => {" Safe to repeat.", ""}
  }

  defp without_repeats(%{"name" => name} = tool) do
    case @repeats do
      %{^name => {said, short}} ->
        Map.update!(tool, "description", &String.replace(&1, said, short))

      _ ->
        tool
    end
  end

  defp put_new_properties_schema(%{"outputSchema" => _} = tool),
    do: put_in(tool, ["outputSchema", "properties", "new_properties"], %{"type" => "string"})

  defp put_new_properties_schema(tool), do: tool

  defp put_index_schema(tool),
    do: put_in(tool, ["outputSchema", "properties", "index"], %{"type" => "string"})

  @doc """
  `wire_list/0` over the tools whose name `listed?` accepts. The snapshot
  (`mix engram.mcp.tools_json`) passes `&(not dark?(&1))`: it cannot read
  runtime flags, and a dark tool must not reach a published listing.
  """
  @spec wire_list((String.t() -> boolean())) :: [map()]
  def wire_list(listed?), do: list() |> Enum.filter(&listed?.(&1.name)) |> wire()

  # Listed up to 0.126.0 and replaced since.
  @listed_until_15 ~w(get_notes list_tags list_fields create_folder suggest_folder
    rename_note rename_folder move_attachment delete_note delete_folder
    delete_attachment get_attachment_download_target get_attachment_upload_target
    create_upload_link)

  @doc """
  The replaced tools ChatGPT still gets beside `wire_list/0`, with the
  schemas they were published with. OpenAI scans the published plugin's
  list: a tool missing from it is gone for users at once, a new one waits for
  automated checks. Without the overlap ChatGPT users could not read, move or
  delete in between. Ends with the `mcp_chatgpt_old_tools` flag.
  """
  @spec wire_replaced() :: [map()]
  def wire_replaced,
    do: aliases() |> Enum.filter(&(&1.name in @listed_until_15 and listed?(&1.name))) |> wire()

  @doc "What ChatGPT is listed beside `wire_list/0`: the replaced tools, `search` and `fetch`, the import of its chat files, and what its own screens call."
  @spec wire_chatgpt() :: [map()]
  def wire_chatgpt do
    if(overlap?(), do: wire_replaced(), else: []) ++
      if(Citations.enabled?(), do: wire(citations()), else: []) ++
      if(listed?(@chat_files), do: wire_list(&(&1 == @chat_files)), else: []) ++
      if(Mentions.enabled?(), do: wire(mentions()), else: []) ++
      if(Profile.enabled?(), do: wire(profile()), else: [])
  end

  @doc "Whether ChatGPT is listed anything more. Asked before its OAuth client is looked up."
  @spec chatgpt_extras?() :: boolean()
  def chatgpt_extras?,
    do:
      overlap?() or Citations.enabled?() or Mentions.enabled?() or Profile.enabled?() or
        listed?(@chat_files)

  @doc "Whether the replaced tools are still listed for ChatGPT."
  @spec overlap?() :: boolean()
  def overlap?, do: Engram.ServiceConfig.get(:mcp_chatgpt_old_tools, true) == true

  defp wire(tools) do
    Enum.map(tools, fn t ->
      base = %{
        "name" => t.name,
        "title" => t.title,
        "description" => t.description,
        "inputSchema" => Map.put(t.inputSchema, "additionalProperties", false),
        "annotations" => t.annotations
      }

      # Only for converted tools (#1660). An `outputSchema` a tool cannot
      # honour is worse than none: a client generates types from it.
      base =
        case t[:outputSchema] do
          nil -> base
          schema -> Map.put(base, "outputSchema", schema)
        end

      own_meta = wire_meta(t.name) || %{}
      Map.merge(base, ToolMeta.descriptor(t.name, own_meta))
    end)
  end

  # MCP Apps (spec 2026-12-18 section 6.1): the tool names the `ui://`
  # resource a host renders inline with its result. Hosts without MCP Apps
  # ignore it and show the text, which carries the link. Only while the
  # widget flag is on; the snapshot never lists the tool, so never reads it.
  defp wire_meta(name) when name in ["upload_attachment", "create_upload_link"] do
    if Engram.Attachments.UploadLinks.enabled?(:widget),
      do: %{"ui" => %{"resourceUri" => Engram.MCP.Resources.app_uri()}}
  end

  # ChatGPT's `openai/fileParams` (spec 2026-12-18 section 7.2): ChatGPT
  # fills the named argument with `{download_url, file_id}` objects for files
  # in the chat or the user's Library. Other hosts ignore the key.
  defp wire_meta("import_chat_files"), do: %{"openai/fileParams" => ["files"]}

  defp wire_meta("get_account"), do: %{"openai/profile" => true}

  defp wire_meta(_name), do: nil

  # Tools behind a default-off flag: unlisted while it is off (their handler
  # refuses a direct call too).
  @dark ~w(import_chat_files setup_index)

  @doc "Whether `name` is listed only while its feature flag is on."
  @spec dark?(String.t()) :: boolean()
  def dark?(name), do: name in @dark

  defp listed?("create_upload_link"), do: Engram.Attachments.UploadLinks.enabled?()
  defp listed?("import_chat_files"), do: Engram.Attachments.RemoteImport.enabled?()
  defp listed?("setup_index"), do: VaultIndex.enabled?()
  defp listed?(_name), do: true

  defp with_annotations(%{name: name} = tool) do
    {title, read_only, destructive, idempotent} = Map.fetch!(@annotations, name)

    Map.merge(tool, %{
      title: title,
      annotations: %{
        "title" => title,
        "readOnlyHint" => read_only,
        "destructiveHint" => destructive,
        "idempotentHint" => idempotent,
        "openWorldHint" => false
      }
    })
  end

  defp with_vault_id(%{name: name} = tool) when name in @vault_scoping_exempt, do: tool

  # search_notes spans all vaults by default, so vault_id is an optional narrower
  # there — not the "required when multi-vault" contract the other tools carry.
  defp with_vault_id(%{name: "search_notes"} = tool) do
    put_vault_id_property(tool, %{
      "type" => "string",
      "description" => "Vault name or ID. Omit to search every vault."
    })
  end

  defp with_vault_id(tool), do: put_vault_id_property(tool, @vault_id_property)

  # `put_in(tool, [:inputSchema, "properties", "vault_id"], ...)` would raise
  # if a future tool def ever omitted "properties" — a single malformed tool
  # def would then crash Tools.list/0 for every tool, since it's rebuilt on
  # every request (found in adversarial review of #1491/#1492's fix).
  defp put_vault_id_property(tool, property) do
    update_in(tool, [:inputSchema, "properties"], fn
      nil -> %{"vault_id" => property}
      properties -> Map.put(properties, "vault_id", property)
    end)
  end

  @spec get(String.t()) :: {:ok, tool_def()} | :error
  def get(name) do
    case Enum.find(all_callable(), &(&1.name == name)) do
      nil -> :error
      tool -> {:ok, tool}
    end
  end

  @doc "Tool names that take no `vault_id` — see `@vault_scoping_exempt`."
  @spec vault_scoping_exempt() :: [String.t()]
  def vault_scoping_exempt, do: @vault_scoping_exempt

  # -- Tool definitions --

  defp list_vaults_def do
    %{
      name: "list_vaults",
      description:
        "List the vaults this connection can use. Other tools take a name or ID as vault_id; search_notes without one searches them all.",
      inputSchema: %{"type" => "object", "properties" => %{}},
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "vaults" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "id" => %{"type" => "string", "description" => "Vault UUID"},
                # Nullable on purpose: `name` is a VIRTUAL field and
                # `decrypt_vault_if_needed/2` returns the row undecrypted on a
                # crypto failure, leaving it nil. A client validating against
                # this schema would turn a degraded-but-readable listing into a
                # hard failure — on list_vaults, which is the recovery path.
                "name" => %{"type" => ["string", "null"], "description" => "Display name"},
                # Display only — deliberately NOT advertised as a vault_id ref.
                # Resolution puts exact display name before slug (#1665), so a
                # vault whose slug is ALSO another vault's literal name loses:
                # emit `test-vault` for vault A, pass it back, and it resolves
                # to the vault literally NAMED "test-vault". `id` is in this
                # same payload and always round-trips; pointing a code-mode
                # client at the one handle that does not would be a
                # wrong-target write.
                "slug" => %{"type" => "string", "description" => "URL-safe handle"},
                "is_default" => %{"type" => "boolean"},
                # Present only when set. The vault's Obsidian plugin is below
                # the minimum version, so its sync is refused until updated.
                "sync_blocked" => %{
                  "type" => "string",
                  "enum" => ["plugin_upgrade_required"],
                  "description" =>
                    "Present when this vault's Obsidian plugin must be updated before it syncs again"
                }
              },
              "required" => ["id", "name", "slug", "is_default"]
            }
          }
        },
        "required" => ["vaults"]
      },
      handler: &Handlers.handle("list_vaults", &1, &2, &3)
    }
  end

  # Model-initiated as well as user-initiated: a model sees friction (a failed
  # call, a poor result, a missing capability) the user would never report.
  # The note-content ban matters more here than for most vendors' feedback
  # tools: our results ARE the user's private notes.
  defp send_feedback_def do
    %{
      name: "send_feedback",
      description:
        "Tell the Engram team about a bug, an idea or a missing capability, when the user asks or an Engram tool fell short. Cannot be taken back. Never include note content, titles, paths or personal data.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "message" => %{
            "type" => "string",
            "minLength" => 1,
            "maxLength" => 2_000,
            "description" => "What happened"
          },
          "category" => %{
            "type" => "string",
            "enum" => ~w(bug idea confusing love missing_capability),
            "description" => "missing_capability: no tool did what was needed"
          },
          "initiated_by" => %{
            "type" => "string",
            "enum" => ~w(user model),
            "description" => "user if they asked for this"
          },
          "tool_name" => %{
            "type" => "string",
            "description" => "Tool it is about"
          }
        },
        "required" => ["message", "initiated_by"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{"status" => %{"type" => "string", "enum" => ["sent"]}},
        "required" => ["status"]
      },
      handler: &Handlers.handle("send_feedback", &1, &2, &3)
    }
  end

  defp search_def do
    %{
      name: "search",
      description:
        "Search the user's notes in every vault this connection can use. Returns up to 10 notes, best first, each with an id for fetch and a link to the note.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string", "description" => "What to look for"}
        },
        "required" => ["query"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "results" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "id" => %{"type" => "string"},
                "title" => %{"type" => "string"},
                "url" => %{"type" => "string", "description" => "Opens the note in Engram"}
              },
              "required" => ["id", "title", "url"]
            }
          }
        },
        "required" => ["results"]
      },
      handler: &Citations.search/3
    }
  end

  defp fetch_def do
    %{
      name: "fetch",
      description:
        "Read one note by the id search returned. A long note comes in parts: metadata.next_id is the id of the next one.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string", "description" => "An id from search or next_id"}
        },
        "required" => ["id"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string"},
          "title" => %{"type" => "string"},
          "text" => %{"type" => "string", "description" => "The note's markdown"},
          "url" => %{"type" => "string", "description" => "Opens the note in Engram"},
          "metadata" => %{
            "type" => "object",
            "properties" => %{
              "path" => %{"type" => "string"},
              "vault" => %{"type" => "string"},
              "next_id" => %{"type" => "string", "description" => "Absent on the last part"}
            }
          }
        },
        "required" => ["id", "title", "text", "url"]
      },
      handler: &Citations.fetch/3
    }
  end

  defp mention_notes_def do
    %{
      name: "mention_notes",
      description:
        "Suggests notes by name while the user types an @ mention. To find notes by content use search_notes.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" => "Part of a name or path. Empty: the notes changed last"
          }
        },
        "required" => ["query"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "items" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "type" => %{"type" => "string", "const" => "resource_link"},
                "uri" => %{"type" => "string"},
                "name" => %{"type" => "string"},
                "title" => %{"type" => "string"},
                "mimeType" => %{"type" => "string"}
              },
              "required" => ["type", "uri", "name"]
            }
          }
        },
        "required" => ["items"]
      },
      handler: &Mentions.search/3
    }
  end

  defp get_account_def do
    %{
      name: "get_account",
      description: "Says which Engram account this connection is, to tell several apart.",
      inputSchema: %{"type" => "object", "properties" => %{}},
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string"},
          "nickname" => %{"type" => "string", "description" => "The name of its first vault"}
        },
        "required" => ["id"],
        "additionalProperties" => false
      },
      handler: &Profile.get/3
    }
  end

  defp set_vault_def do
    %{
      name: "set_vault",
      description:
        "Validate and echo a vault by name or ID. NOTE: this does NOT persist an " <>
          "active vault; MCP keeps no state between calls. To read or write a " <>
          "specific vault, pass its vault_id on each tool call; a vault's name works " <>
          "there too, so this need not be called first. Use list_vaults to see them.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "vault_id" => %{
            "type" => "string",
            "description" => "Vault to validate: its name (e.g. \"Engram\") or its UUID"
          }
        }
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          # Null when called with no vault_id: the tool then only explains that
          # MCP holds no active-vault state, so there is no vault to report.
          "vault" => %{
            "type" => ["object", "null"],
            "properties" => %{
              "id" => %{"type" => "string"},
              "name" => %{"type" => ["string", "null"]},
              "slug" => %{"type" => "string"},
              "is_default" => %{"type" => "boolean"}
            },
            "required" => ["id", "name", "slug", "is_default"]
          }
        },
        "required" => ["vault"]
      },
      handler: &Handlers.handle("set_vault", &1, &2, &3)
    }
  end

  defp search_notes_def do
    %{
      name: "search_notes",
      # Listed by `says_index/1` with the flag on only.
      gated_params: {&VaultIndex.enabled?/0, %{"properties" => @properties_param}},
      description:
        "Search notes by meaning, exact words or both, in every vault unless vault_id is given. Without query, lists the latest updated notes; with similar_to, notes like that one. Filters always apply.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" => "Omit to list recent notes"
          },
          "similar_to" => %{
            "type" => "string",
            "description" => "Note path. Not with query."
          },
          "limit" => %{
            "type" => "integer",
            "description" => "Results, 1 to 20",
            "default" => 5,
            "minimum" => 1
          },
          "tags" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Notes must carry these tags"
          },
          "folder" => %{
            "type" => "string",
            "description" => "With a query, can miss notes in subfolders"
          },
          "type" => %{
            "type" => "string",
            "description" => "Frontmatter type, any case"
          },
          "fields" => %{
            "type" => "array",
            "description" =>
              "Frontmatter filters; all must match. eq, in: exact. gt to lte: numbers or ISO dates. after, before: ISO dates. list_properties has the names.",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "key" => %{"type" => "string"},
                "op" => %{
                  "type" => "string",
                  "enum" => ~w(eq in gt gte lt lte after before),
                  "default" => "eq"
                },
                "value" => %{}
              },
              "required" => ["key", "value"]
            }
          },
          "created_after" => %{
            "type" => "string",
            "description" => "ISO 8601, inclusive"
          },
          "created_before" => %{
            "type" => "string",
            "description" => "Same"
          },
          "updated_after" => %{
            "type" => "string",
            "description" => "Same"
          },
          "updated_before" => %{
            "type" => "string",
            "description" => "Same. Can miss the last hour of edits."
          },
          "mode" => %{
            "type" => "string",
            "enum" => ["hybrid", "keyword", "vector"],
            "description" => "keyword: exact terms, code. vector: meaning. hybrid: both.",
            "default" => "hybrid"
          },
          "diversity" => %{
            "type" => "number",
            "minimum" => 0,
            "maximum" => 1,
            "description" => "0 most relevant, 1 most varied"
          }
        }
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "results" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "score" => %{"type" => "number"},
                # Every field below comes off a search hit whose shape varies by
                # backend and index age, so each is nullable rather than
                # required. `format_search_result/3` already omits the missing
                # ones from the markdown; the schema says the same thing.
                "title" => %{"type" => ["string", "null"]},
                "heading_path" => %{"type" => ["string", "null"]},
                "source_path" => %{"type" => ["string", "null"]},
                "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
                "text" => %{"type" => "string", "description" => "Matched chunk"},
                # Present only in cross-vault mode, matching the rendered label.
                "vault_id" => %{"type" => ["string", "null"]},
                "vault" => %{"type" => ["string", "null"]}
              },
              "required" => ["score", "text"]
            }
          }
        },
        "required" => ["results"]
      },
      handler: &Handlers.handle("search_notes", &1, &2, &3)
    }
  end

  defp list_tags_def do
    %{
      name: "list_tags",
      description:
        "List all tags in the personal knowledge base with document counts. " <>
          "Use to explore what topics exist in the vault.",
      inputSchema: %{"type" => "object", "properties" => %{}},
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "tags" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "name" => %{"type" => "string"},
                "count" => %{"type" => "integer", "description" => "Notes carrying this tag"}
              },
              "required" => ["name", "count"]
            }
          }
        },
        "required" => ["tags"]
      },
      handler: &Handlers.handle("list_tags", &1, &2, &3)
    }
  end

  defp list_fields_def do
    %{
      name: "list_fields",
      description:
        "List every frontmatter field used in the vault: its name, value kinds " <>
          "(string, boolean, number, date), how many notes carry it, whether notes hold " <>
          "a list of values, the number or date range, and the most used values with " <>
          "counts. Call this before filtering search_notes by frontmatter: pass a field's " <>
          "name as the key of a search_notes `fields` filter, with one of its values " <>
          "(exact match) or a bound inside its range.",
      inputSchema: %{"type" => "object", "properties" => %{}},
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "fields" => %{
            "type" => "array",
            "items" => field_schema()
          },
          "filterable" => %{
            "type" => "boolean",
            "description" => "Whether search_notes accepts fields filters on this server yet"
          }
        },
        "required" => ["fields", "filterable"]
      },
      handler: &Handlers.handle("list_fields", &1, &2, &3)
    }
  end

  defp field_schema do
    range = fn type ->
      %{
        "type" => ["object", "null"],
        "properties" => %{"min" => %{"type" => type}, "max" => %{"type" => type}},
        "required" => ["min", "max"]
      }
    end

    %{
      "type" => "object",
      "properties" => %{
        "name" => %{
          "type" => "string",
          "description" => "The key to pass in a search_notes fields filter"
        },
        "kinds" => %{
          "type" => "array",
          "items" => %{"type" => "string", "enum" => ~w(string boolean number date)}
        },
        "list" => %{
          "type" => "boolean",
          "description" => "Some note holds several values for this field"
        },
        "note_count" => %{"type" => "integer", "description" => "Notes carrying it"},
        "number_range" => range.("number"),
        "date_range" => Map.put(range.("string"), "description", "ISO dates or datetimes (UTC)"),
        "values" => %{
          "type" => "array",
          "description" => "Most used exact values (at most 50), most notes first",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "value" => %{"type" => "string"},
              "count" => %{"type" => "integer"}
            },
            "required" => ["value", "count"]
          }
        }
      },
      "required" => ~w(name kinds list note_count number_range date_range values)
    }
  end

  defp list_properties_def do
    %{
      name: "list_properties",
      description:
        "List the tags and frontmatter fields used in a vault, with note counts, value kinds, " <>
          "ranges and the most used values. Use it to see what topics exist, or to get exact " <>
          "names and values for the tags and fields filters of search_notes.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "cursor" => %{"type" => "string", "description" => "next_cursor from the last reply"}
        }
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "tags" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "name" => %{"type" => "string"},
                "count" => %{"type" => "integer"}
              },
              "required" => ["name", "count"]
            }
          },
          "fields" => %{"type" => "array", "items" => field_schema()},
          "next_cursor" => %{"type" => ["string", "null"], "description" => "null at the end"}
        },
        "required" => ["tags", "fields", "next_cursor"]
      },
      handler: &Handlers.handle("list_properties", &1, &2, &3)
    }
  end

  defp update_frontmatter_def do
    lists = %{"type" => "object", "additionalProperties" => %{"type" => "array"}}

    %{
      name: "update_frontmatter",
      description:
        "Change a note's frontmatter (Obsidian properties, tags included) without touching the body. Name each property once, in set, unset, add or remove. The note must exist; a missing block is created. Tags in the body are not changed.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Note path"},
          "set" => %{
            "type" => "object",
            "description" =>
              "Properties to create or replace, e.g. {\"status\": \"done\"}. Dates as YYYY-MM-DD."
          },
          "unset" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Properties to remove"
          },
          "add" =>
            Map.put(
              lists,
              "description",
              "Values to add to list properties, e.g. {\"tags\": [\"work\"]}"
            ),
          "remove" => Map.put(lists, "description", "Values to take out of list properties"),
          "base_hash" => @edit_base_hash_prop
        },
        "required" => ["path"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          Map.merge(@index_delay_properties, %{
            "path" => %{"type" => "string"},
            "frontmatter" => %{"type" => "object"}
          }),
        "required" => ["path"]
      },
      gated_params: {&BulkProperties.enabled?/0, @bulk_params},
      instead_of: %{"path" => "paths"},
      handler: &Handlers.handle("update_frontmatter", &1, &2, &3)
    }
  end

  # A folder that holds only attachments or subfolders counts 0 (#3244).
  @folder_count_desc "Notes directly inside. 0 does not mean empty: " <>
                       "attachments and subfolders are not counted"

  defp list_folders_def do
    %{
      name: "list_folders",
      description:
        "List all folders in the personal knowledge base with note counts. " <>
          "Use to understand the vault's organization.",
      inputSchema: %{"type" => "object", "properties" => %{}},
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "folders" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                # The RAW folder path, which is what list_folder takes back.
                # The markdown table shows "(root)" for the empty one; that is
                # a label, not a value, and is deliberately not emitted here.
                "folder" => %{
                  "type" => "string",
                  "description" => ~s(Folder path; "" is the vault root)
                },
                "count" => %{"type" => "integer", "description" => @folder_count_desc}
              },
              "required" => ["folder", "count"]
            }
          }
        },
        "required" => ["folders"]
      },
      handler: &Handlers.handle("list_folders", &1, &2, &3)
    }
  end

  # A tool of its own, not a `list_folder` option: with the option, three ChatGPT
  # trials out of three saved an index without showing a draft (2026-12-28).
  defp setup_index_def do
    %{
      name: "setup_index",
      description:
        "Call first to write or improve a folder's index (a note: what belongs there, " <>
          "how notes are written) or to organize it. Returns facts and steps; saves nothing.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{"type" => "string", "description" => "Omit for the whole vault"}
        }
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{"type" => "string"},
          "overview" => %{"type" => "string"},
          "index" => %{"type" => "string"},
          "next" => %{"type" => "string"}
        },
        "required" => ["folder", "overview"]
      },
      handler: &Handlers.handle("setup_index", &1, &2, &3)
    }
  end

  defp list_folder_def do
    %{
      name: "list_folder",
      description:
        "List the notes, attachments and subfolders directly in one folder. With recursive, also every folder below it, with note counts. To find notes by content use search_notes.",
      # Listed by `says_index/1` with the flag on only.
      gated_params: {&VaultIndex.enabled?/0, %{"properties" => @properties_param}},
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{
            "type" => "string",
            "description" => "Folder path. Omit for the vault root."
          },
          "recursive" => %{
            "type" => "boolean",
            "description" => "Include every folder below"
          },
          "cursor" => %{
            "type" => "string",
            "description" => "next_cursor from the last reply"
          },
          "limit" => %{
            "type" => "integer",
            "description" => "Notes per page: default 200, at most 1000"
          }
        }
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{"type" => "string", "description" => ~s(Folder listed; "" is the root)},
          "next_cursor" => %{
            "type" => ["string", "null"],
            "description" =>
              "Pass as cursor to list the next page; null on the last page. Attachments and subfolders come before notes."
          },
          "truncated" => %{
            "type" => "boolean",
            "description" =>
              "True while more entries remain (next_cursor is not null): this page is not the whole folder."
          },
          "notes" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                # Nullable as deliberate slack, NOT for list_vaults' reason:
                # `list_notes_in_folder` decrypts with `decrypt_or_raise!`, so
                # a row never arrives undecrypted the way a vault can. `title`
                # falls back to the filename stem and is in practice always
                # present. Declared nullable anyway because a required field
                # that turns up absent is a hard client failure, while an
                # unexpected null is not.
                "title" => %{"type" => ["string", "null"]},
                "path" => %{"type" => "string", "description" => "Vault-relative path"},
                "tags" => %{"type" => "array", "items" => %{"type" => "string"}}
              },
              "required" => ["title", "path", "tags"]
            }
          },
          "attachments" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "name" => %{"type" => "string"},
                "path" => %{"type" => "string"}
              },
              "required" => ["name", "path"]
            }
          },
          "folders" => %{
            "type" => "array",
            "description" => "Direct subfolders, or every descendant when recursive was true.",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "folder" => %{"type" => "string"},
                "count" => %{"type" => "integer", "description" => @folder_count_desc}
              },
              "required" => ["folder", "count"]
            }
          }
        },
        "required" => ["folder", "notes", "attachments", "folders", "next_cursor", "truncated"]
      },
      handler: &Handlers.handle("list_folder", &1, &2, &3)
    }
  end

  defp create_folder_def do
    %{
      name: "create_folder",
      description:
        "Create an explicit empty folder in the personal knowledge base. " <>
          "Use to scaffold folder structure before placing notes. Idempotent: " <>
          "calling with an existing folder name succeeds without creating duplicates.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{
            "type" => "string",
            "description" => "Folder path, e.g. \"Projects/Active\""
          }
        },
        "required" => ["folder"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{"folder" => %{"type" => "string"}},
        "required" => ["folder"]
      },
      handler: &Handlers.handle("create_folder", &1, &2, &3)
    }
  end

  defp suggest_folder_def do
    %{
      name: "suggest_folder",
      description:
        "Find the best existing folder for a new note based on a description of its content. " <>
          "Call before create_note when the right folder is unclear.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "description" => %{
            "type" => "string",
            "description" => "What the note is about"
          },
          "limit" => %{
            "type" => "integer",
            "description" => "Number of suggestions (1-10, default 5)",
            "default" => 5
          }
        },
        "required" => ["description"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "suggestions" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "rank" => %{"type" => "integer"},
                # Raw path; "" is the root. The table renders "(root)", which
                # is a label and not a value a client can pass back.
                "folder" => %{"type" => "string"},
                "count" => %{"type" => "integer"}
              },
              "required" => ["rank", "folder", "count"]
            }
          }
        },
        "required" => ["suggestions"]
      },
      handler: &Handlers.handle("suggest_folder", &1, &2, &3)
    }
  end

  # What a read (and write_note/create_note) returns as `content_hash` and
  # write_note takes back as `base_hash`. One definition so they cannot
  # describe it differently.
  @content_hash_prop %{
    "type" => ["string", "null"],
    "description" =>
      "Hash of exactly the content returned (from a write: of the note as saved, the same " <>
        "hash read_notes returns). Pass it to write_note as base_hash so the write refuses " <>
        "if the note changed since. Null for a section or outline read: the hash would " <>
        "name the whole note, not the part returned. Missing after a write that kept " <>
        "another value for a property than the text you sent: read the note before you " <>
        "replace it again."
  }

  # The optional compare-and-swap guard edit_note and append_to_note take
  # (#2480). write_note's own is required to replace, so it says so itself.

  defp get_note_def do
    %{
      name: "get_note",
      description:
        "Retrieve the full content of a specific note. " <>
          "Use after searching to read a complete note.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "source_path" => %{
            "type" => "string",
            "description" => "The path of the note (e.g. \"Health/Omega Oils.md\")"
          }
        },
        "required" => ["source_path"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Vault-relative path"},
          "title" => %{"type" => ["string", "null"]},
          "folder" => %{"type" => "string"},
          "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
          "content" => %{"type" => "string"},
          "content_hash" => @content_hash_prop
        },
        "required" => ["path", "title", "folder", "tags", "content"]
      },
      handler: &Handlers.handle("get_note", &1, &2, &3)
    }
  end

  # The old name for `read_notes`. A client that connected while get_notes
  # declared an outputSchema keeps that list and refuses a reply without
  # structuredContent, so under this name a reply always carries one.
  # ChatGPT lists it beside read_notes for a while (`wire_replaced/0`), so it
  # says which to pick, and its default is the one its handler has.
  defp get_notes_def do
    tool = read_notes_def()

    format = %{
      tool.inputSchema["properties"]["format"]
      | "default" => "both",
        "description" =>
          "both, and text under this older name: each note twice. json: structuredContent, for programs."
    }

    %{
      tool
      | name: "get_notes",
        description: "Older name of read_notes, which sends each note once. " <> tool.description,
        inputSchema: put_in(tool.inputSchema, ["properties", "format"], format),
        handler: &Handlers.get_notes_wire(&1, &2, &3)
    }
  end

  defp read_notes_def do
    %{
      name: "read_notes",
      description:
        "Read 1 to 20 notes in full. An attachment path returns its download address. For a long note, outline returns its headings and section one heading's part. A reply that did not fit gives a next_cursor. A path with nothing there is reported and does not fail the call.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "paths" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Note paths, e.g. [\"Health/A.md\"]"
          },
          "section" => %{
            "type" => "string",
            "description" => "Heading without #, subsections included. One path only."
          },
          "outline" => %{
            "type" => "boolean",
            "default" => false,
            "description" => "Headings only, no text"
          },
          "include_links" => %{
            "type" => "boolean",
            "default" => false,
            "description" =>
              "Add backlinks, links out, attachments and broken links. Can trail an edit by a minute."
          },
          "cursor" => %{
            "type" => "string",
            "description" => "next_cursor from the last reply; keep the other arguments"
          },
          "format" => %{
            "type" => "string",
            "enum" => ["both", "text", "json"],
            "default" => "text",
            "description" =>
              "text: a text block. json: structuredContent, for programs. both: twice."
          }
        },
        "required" => ["paths"]
      },
      # No outputSchema, on purpose. A tool that declares one must always send
      # structuredContent, and Claude Code then shows the model that instead of
      # the text block: the note text would have to be in both.
      handler: &Handlers.read_notes_wire(&1, &2, &3)
    }
  end

  defp create_note_def do
    %{
      name: "create_note",
      description:
        "Create a note from a title. Engram picks the best folder unless one is given, and creates the folder if needed. Never overwrites: fails if the path is taken. To choose the exact path use write_note.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "title" => %{"type" => "string", "description" => "Title for the new note"},
          "content" => %{"type" => "string", "description" => "Markdown"},
          "suggested_folder" => %{
            "type" => "string",
            "description" => "Folder the user named. Omit to let Engram choose."
          }
        },
        "required" => ["title", "content"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "path" => %{
              "type" => "string",
              "description" => "Where the note landed; the server picks the folder"
            },
            "content_hash" => @content_hash_prop
          }
          |> Map.merge(@index_delay_properties),
        "required" => ["path"]
      },
      handler: &Handlers.handle("create_note", &1, &2, &3)
    }
  end

  defp write_note_def do
    %{
      name: "write_note",
      description:
        "Create a note at an exact path, or replace all of its text. Replacing needs base_hash from a full read_notes read, and writes nothing if the note changed since. For part of a note use edit_note or append_to_note. create_note takes a title and can pick the folder.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Full path, e.g. \"Health/New Note.md\""
          },
          "content" => %{"type" => "string", "description" => "Full markdown"},
          "base_hash" => %{
            "type" => "string",
            "description" => "content_hash from read_notes. Required when the note exists."
          }
        },
        "required" => ["path", "content"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{"path" => %{"type" => "string"}, "content_hash" => @content_hash_prop}
          |> Map.merge(@index_delay_properties),
        "required" => ["path"]
      },
      handler: &Handlers.handle("write_note", &1, &2, &3)
    }
  end

  defp append_to_note_def do
    %{
      name: "append_to_note",
      description:
        "Add text at the end of a note, or at the top. Creates a missing note, headed # <name>. Repeating the call adds the text again. To change existing text use edit_note or write_note.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Note path"},
          "text" => %{"type" => "string", "description" => "Markdown to add"},
          "position" => %{
            "type" => "string",
            "enum" => ["end", "start"],
            "default" => "end",
            "description" => "start: above the text, below any frontmatter"
          },
          "base_hash" => @edit_base_hash_prop
        },
        "required" => ["path", "text"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "path" => %{"type" => "string"},
            "created" => %{
              "type" => "boolean",
              "description" => "true when the note did not exist and was created"
            }
          }
          |> Map.merge(@index_delay_properties),
        "required" => ["path", "created"]
      },
      handler: &Handlers.handle("append_to_note", &1, &2, &3)
    }
  end

  defp edit_note_def do
    %{
      name: "edit_note",
      description:
        "Change part of a note: replace_text swaps exact text, replace_section replaces what is under a heading, insert_section adds under one. Writes nothing if there is no match. For the whole note use write_note, to add at the end append_to_note, for properties update_frontmatter.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Note path"
          },
          "mode" => %{
            "type" => "string",
            "enum" => ["replace_text", "replace_section", "insert_section"],
            "description" => "How to edit"
          },
          "find" => %{
            "type" => "string",
            "description" => "replace_text: exact text"
          },
          "replace" => %{
            "type" => "string",
            "description" => "replace_text: new text"
          },
          "occurrence" => %{
            "type" => "integer",
            "description" => "replace_text: 0 first, 1 second, -1 all",
            "default" => 0,
            "minimum" => -1
          },
          "expected_replacements" => %{
            "type" => "integer",
            "description" => "replace_text: fail unless this many match"
          },
          "heading" => %{
            "type" => "string",
            "description" => "Sections: heading without #"
          },
          "content" => %{
            "type" => "string",
            "description" => "Sections: markdown"
          },
          "level" => %{
            "type" => "integer",
            "description" => "Sections: heading level",
            "default" => 2,
            "minimum" => 1,
            "maximum" => 6
          },
          "position" => %{
            "type" => "string",
            "enum" => ["start", "end"],
            "default" => "end",
            "description" => "insert_section: top or end of the section"
          },
          "base_hash" => @edit_base_hash_prop
        },
        "required" => ["path", "mode"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "path" => %{"type" => "string"},
            "mode" => %{"type" => "string"},
            "replacements" => %{
              "type" => ["integer", "null"],
              "description" => "replace_text: occurrences replaced; null for the section modes"
            },
            "heading" => %{
              "type" => ["string", "null"],
              "description" =>
                "replace_section and insert_section: the heading edited; null for replace_text"
            }
          }
          |> Map.merge(@index_delay_properties),
        "required" => ["path", "mode"]
      },
      # Undocumented back-compat aliases for find/replace (Handlers.run_edit
      # falls back to these), kept off the public schema so a client building
      # from it sees one spelling. Must still pass dispatch-level argument
      # validation.
      hidden_params: ~w(old_text new_text),
      handler: &Handlers.handle("edit_note", &1, &2, &3)
    }
  end

  defp patch_note_def do
    %{
      name: "patch_note",
      description:
        "Find exact text in an existing note and replace it. Replaces the first occurrence " <>
          "by default; set occurrence to -1 for all, or 1 for the second. Fails if the text " <>
          "is not found. To replace everything under a heading use update_section. To add " <>
          "text use append_to_note. To rewrite the whole note use write_note.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Full path of the note"},
          "find" => %{"type" => "string", "description" => "Exact text to find"},
          "replace" => %{"type" => "string", "description" => "Text to replace it with"},
          "occurrence" => %{
            "type" => "integer",
            "description" => "Which occurrence (0=first, 1=second, -1=all)",
            "default" => 0,
            "minimum" => -1
          }
        },
        "required" => ["path", "find", "replace"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "path" => %{"type" => "string"},
            "replacements" => %{"type" => "integer", "description" => "Occurrences replaced"}
          }
          |> Map.merge(@index_delay_properties),
        "required" => ["path", "replacements"]
      },
      handler: &Handlers.handle("patch_note", &1, &2, &3)
    }
  end

  defp update_section_def do
    %{
      name: "update_section",
      description:
        "Replace everything under one heading in an existing note, up to the next heading " <>
          "of the same or higher level. The heading line itself is kept. Fails if the heading " <>
          "is not found. To change a specific passage use patch_note. To add text at the end " <>
          "use append_to_note.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Full path of the note"},
          "heading" => %{
            "type" => "string",
            "description" => "Heading text without # prefix (e.g. \"Shopping List\")"
          },
          "content" => %{
            "type" => "string",
            "description" => "New content to place under the heading"
          },
          "level" => %{
            "type" => "integer",
            "description" => "Heading level 1-6 (default 2 for ##)",
            "default" => 2,
            "minimum" => 1,
            "maximum" => 6
          }
        },
        "required" => ["path", "heading", "content"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "path" => %{"type" => "string"},
            "heading" => %{"type" => "string"}
          }
          |> Map.merge(@index_delay_properties),
        "required" => ["path", "heading"]
      },
      handler: &Handlers.handle("update_section", &1, &2, &3)
    }
  end

  # Fields every per-item result of move_item and delete_item carries.
  @item_result_properties %{
    "kind" => %{"type" => "string", "enum" => ["note", "attachment", "folder"]},
    "ok" => %{"type" => "boolean"},
    "error" => %{"type" => "string"},
    "error_code" => %{"type" => "string"},
    "notes" => %{"type" => "integer", "description" => "Folders: notes affected"},
    "attachments" => %{"type" => "integer", "description" => "Folders: attachments affected"}
  }

  defp move_item_def do
    %{
      name: "move_item",
      description:
        "Rename or move notes, attachments and folders, up to #{Items.max_items()} at once. " <>
          "Folders move whole. Links to a moved note are updated. Never overwrites: an item " <>
          "whose new path is taken fails, and the others still move.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "paths" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "minItems" => 1,
            "maxItems" => Items.max_items(),
            "description" => "What to move. End one with / to mean a folder."
          },
          "to" => %{
            "type" => "string",
            "description" => "The new path, or a folder ending in / to move into"
          }
        },
        "required" => ["paths", "to"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "results" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" =>
                Map.merge(@item_result_properties, %{
                  "from" => %{"type" => "string"},
                  "to" => %{"type" => "string", "description" => "Path as stored"}
                }),
              "required" => ["from", "to", "ok"]
            }
          }
        },
        "required" => ["results"]
      },
      handler: &Items.move/3
    }
  end

  defp delete_item_def do
    %{
      name: "delete_item",
      description:
        "Delete up to #{Items.max_items()} paths into trash. Did the user not ask for this delete, " <>
          "such as after a merge? Ask first. restore_deleted undoes it, with the reply's " <>
          "delete_op_id. A path that holds nothing succeeds with deleted: false.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "paths" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "minItems" => 1,
            "maxItems" => Items.max_items(),
            "description" => "End one with / to mean a folder."
          },
          "recursive" => %{
            "type" => "boolean",
            "default" => false,
            "description" => "Needed for a folder with anything in it"
          }
        },
        "required" => ["paths"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          Map.merge(@undo_properties, %{
            "results" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "properties" =>
                  Map.merge(@item_result_properties, %{
                    "path" => %{"type" => "string"},
                    "deleted" => %{"type" => "boolean"}
                  }),
                "required" => ["path", "ok"]
              }
            }
          }),
        "required" => ["results", "delete_op_id", "restorable_until"]
      },
      handler: &Items.delete/3
    }
  end

  defp rename_note_def do
    %{
      name: "rename_note",
      description:
        "Rename or move one note to a new path; the change syncs to all Obsidian devices " <>
          "and links pointing at it are rewritten in the background. Fails if a note " <>
          "already exists at the new " <>
          "path. To move a whole folder use rename_folder. To move an image or PDF use " <>
          "move_attachment.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "old_path" => %{"type" => "string", "description" => "Current path of the note"},
          "new_path" => %{"type" => "string", "description" => "New path for the note"}
        },
        "required" => ["old_path", "new_path"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "old_path" => %{"type" => "string"},
          "new_path" => %{"type" => "string"}
        },
        "required" => ["old_path", "new_path"]
      },
      handler: &Handlers.handle("rename_note", &1, &2, &3)
    }
  end

  defp rename_folder_def do
    %{
      name: "rename_folder",
      description:
        "Rename or move a folder, including every note, attachment and subfolder inside it. " <>
          "All affected notes are reindexed and synced. To move a single note use rename_note.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "old_folder" => %{"type" => "string", "description" => "Current folder path"},
          "new_folder" => %{"type" => "string", "description" => "New folder path"}
        },
        "required" => ["old_folder", "new_folder"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "old_folder" => %{"type" => "string"},
          "new_folder" => %{"type" => "string"},
          "notes" => %{"type" => "integer", "description" => "Notes repathed"},
          "attachments" => %{"type" => "integer"}
        },
        "required" => ["old_folder", "new_folder", "notes", "attachments"]
      },
      handler: &Handlers.handle("rename_folder", &1, &2, &3)
    }
  end

  defp delete_note_def do
    %{
      name: "delete_note",
      description:
        "Delete one note by path: it moves to trash, " <>
          @trash_window <>
          " The deletion syncs to all connected Obsidian " <>
          "devices. Deleting a path that holds no note succeeds and reports deleted: false. " <>
          "To remove a whole folder use delete_folder. To move a note instead use rename_note. " <>
          "For an image, PDF, or other binary file use delete_attachment.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Path of the note to delete"
          }
        },
        "required" => ["path"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "path" => %{"type" => "string"},
            # The delete is idempotent, so deleting an absent note still
            # succeeds. This says which of the two actually happened.
            "deleted" => %{
              "type" => "boolean",
              "description" => "false when no note existed at that path"
            }
          }
          |> Map.merge(@undo_properties),
        "required" => ["path", "deleted", "delete_op_id", "restorable_until"]
      },
      handler: &Handlers.handle("delete_note", &1, &2, &3)
    }
  end

  defp delete_folder_def do
    %{
      name: "delete_folder",
      description:
        "Delete a folder. Empty-only by default: if the folder contains notes or " <>
          "attachments, the call is refused and reports the counts. Pass recursive: true " <>
          "to delete the folder and everything under it. Everything removed moves to " <>
          "trash, " <> @trash_window <> " Syncs to all connected devices.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{
            "type" => "string",
            "description" => "Folder path to delete, e.g. \"Projects/Old\""
          },
          "recursive" => %{
            "type" => "boolean",
            "description" => "Delete all notes and attachments under the folder (default false)",
            "default" => false
          }
        },
        "required" => ["folder"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "folder" => %{"type" => "string"},
            "notes" => %{"type" => "integer", "description" => "Notes removed"},
            "attachments" => %{"type" => "integer"}
          }
          |> Map.merge(@undo_properties),
        "required" => ["folder", "notes", "attachments", "delete_op_id", "restorable_until"]
      },
      handler: &Handlers.handle("delete_folder", &1, &2, &3)
    }
  end

  defp get_attachment_upload_target_def do
    %{
      name: "get_attachment_upload_target",
      description:
        "Get the endpoints and this account's limits for uploading an attachment " <>
          "(any file type except executables; .md and .canvas are notes, use create_note " <>
          "or write_note). Returns how to send the file yourself " <>
          "using the credential already authorizing this connection: direct to storage " <>
          "for every size when offered, else one raw request for small files and a " <>
          "resumable parts protocol above max_body_bytes. The bytes " <>
          "do not pass through this tool. Call before uploading to learn the size cap " <>
          "and which file types the plan allows.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{},
        "required" => []
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "url" => %{
            "type" => "string",
            "description" =>
              "The single raw request; the fallback when staged_uploads_url is offered"
          },
          "method" => %{"type" => "string"},
          "uploads_url" => %{
            "type" => "string",
            "description" => "Start URL of the parts protocol, for files over max_body_bytes"
          },
          "max_body_bytes" => %{
            "type" => "integer",
            "description" => "Largest file a single raw POST accepts"
          },
          "staged_uploads_url" => %{
            "type" => "string",
            "description" =>
              "When offered, use first: start URL of direct-to-storage uploads, for files of any size"
          },
          "staged_part_size" => %{
            "type" => "integer",
            "description" => "Plaintext part size of a direct-to-storage upload"
          },
          "staged_min_bytes" => %{
            "type" => "integer",
            "description" => "Smallest file a direct-to-storage upload accepts"
          },
          "staged_max_bytes" => %{
            "type" => "integer",
            "description" => "Largest file a direct-to-storage upload accepts"
          },
          "vault_id" => %{"type" => "string", "description" => "Send as the x-vault-id header"},
          # Null means uncapped. The prose renders that as "unlimited"; a
          # client comparing sizes should not have to parse an English word.
          "max_bytes" => %{"type" => ["integer", "null"]},
          "all_types" => %{
            "type" => "boolean",
            "description" => "false means text/* only on this plan"
          }
        },
        "required" => ["url", "method", "vault_id", "all_types"]
      },
      handler: &Handlers.handle("get_attachment_upload_target", &1, &2, &3)
    }
  end

  defp get_attachment_download_target_def do
    %{
      name: "get_attachment_download_target",
      description:
        "Get the URL to download an attachment (image, PDF, or other file) by its " <>
          "vault path, with its size and type. Returns how to fetch the original " <>
          "bytes yourself: straight from storage with a short-lived URL that needs no " <>
          "credential when offered, else with the credential already authorizing this " <>
          "connection. If it answers that the file is being prepared, call it again " <>
          "after the wait it names. The bytes do not pass through this tool.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Vault-relative path of the attachment, e.g. Pics/photo.png"
          }
        },
        "required" => ["path"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "url" => %{
            "type" => "string",
            "description" =>
              "GET this; streams the raw bytes. With an X-Amz-Signature it is its own " <>
                "credential: send no authorization header"
          },
          "method" => %{"type" => "string"},
          "path" => %{"type" => "string"},
          "vault_id" => %{"type" => "string", "description" => "Send as the x-vault-id header"},
          "size_bytes" => %{"type" => "integer"},
          "mime_type" => %{"type" => ["string", "null"]}
        },
        "required" => ["url", "method", "path", "vault_id", "size_bytes"]
      },
      handler: &Handlers.handle("get_attachment_download_target", &1, &2, &3)
    }
  end

  defp upload_attachment_def do
    %{
      name: "upload_attachment",
      description:
        "Add files to a vault folder: any type except executables, .md and .canvas. Source user returns a one-time link, or an upload box where the app shows one, for the user to add files; it lasts 15 minutes. Source agent is only for a client that can send its own HTTP requests with this connection's credential; Claude and ChatGPT chats cannot.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "source" => %{
            "type" => "string",
            "enum" => ["user", "agent"],
            "default" => "user",
            "description" => "Who sends the file"
          },
          "folder" => %{
            "type" => "string",
            "description" => "Folder for the files, \"\" for the root. Required with source user."
          },
          "max_files" => %{
            "type" => "integer",
            "minimum" => 1,
            "maximum" => 50,
            "description" => "source user: default 50"
          },
          "max_total_bytes" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "source user: default 1 GiB"
          }
        }
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "source" => %{"type" => "string", "enum" => ["user", "agent"]},
          "url" => %{
            "type" => "string",
            "description" => "user: the link to give them. agent: where to send the file"
          },
          "max_bytes" => %{
            "type" => ["integer", "null"],
            "description" =>
              "user: most bytes the link takes. agent: largest single file, null if uncapped"
          },
          "expires_at" => %{"type" => "string", "description" => "user: ISO 8601 UTC"},
          "folder" => %{"type" => "string"},
          "max_files" => %{"type" => "integer"},
          "method" => %{"type" => "string", "description" => "agent"},
          "vault_id" => %{"type" => "string", "description" => "agent: the x-vault-id header"}
        },
        "required" => ["source", "url", "max_bytes"]
      },
      handler: &Handlers.handle("upload_attachment", &1, &2, &3)
    }
  end

  defp create_upload_link_def do
    %{
      name: "create_upload_link",
      description:
        "Let the user add files from their own device (images, PDFs, documents, any type " <>
          "except executables; .md and .canvas are refused, use create_note or write_note " <>
          "for those) to one folder of this vault. Call it directly, without " <>
          "asking which upload method to use, whenever the user wants to save, upload or " <>
          "import files that are on their side and you cannot send yourself. Where this " <>
          "chat shows apps, an upload box appears inline with the result; otherwise give " <>
          "the user the returned url to open in any browser, on any device. Either way " <>
          "the link works once, expires in 15 minutes if unopened, only adds files to the " <>
          "folder (it never reads, lists or replaces anything) and counts against the " <>
          "plan's limits. Other upload routes may suit better when the files are already " <>
          "available to you. Afterwards, list_folder shows the new files.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{
            "type" => "string",
            "description" =>
              "Vault folder the files go into, e.g. \"Inbox/Scans\". An empty string " <>
                "means the vault root."
          },
          "max_files" => %{
            "type" => "integer",
            "minimum" => 1,
            "maximum" => 50,
            "description" => "Most files the link accepts (default 50)."
          },
          "max_total_bytes" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" =>
              "Most bytes in total (default 1 GiB, at most 10 GiB and the plan's remaining " <>
                "storage)."
          }
        },
        "required" => ["folder"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "url" => %{"type" => "string", "description" => "Give this to the user to open"},
          "expires_at" => %{
            "type" => "string",
            "description" => "ISO 8601 UTC; the link must be opened before then"
          },
          "folder" => %{"type" => "string", "description" => "Folder the files go into"},
          "max_files" => %{"type" => "integer"},
          "max_bytes" => %{"type" => "integer"}
        },
        "required" => ["url", "expires_at", "folder", "max_files", "max_bytes"]
      },
      handler: &Handlers.handle("create_upload_link", &1, &2, &3)
    }
  end

  # ChatGPT's file object for `openai/fileParams`. Its tool scan rejects a
  # schema that omits any of these four properties or whose `required` is not
  # exactly these two (developers.openai.com/plugins, "Define file inputs").
  # Word for word OpenAI's own example, no added text. Extra fields may still
  # arrive: the server checks each item itself (`RemoteImport.cast_files/1`).
  @chat_file_item %{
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

  defp import_chat_files_def do
    %{
      name: "import_chat_files",
      description:
        "Save files the user already has in this ChatGPT chat or in their ChatGPT Library " <>
          "into a folder of this vault. Call it right away, without asking first or " <>
          "offering other upload methods, whenever the user wants such files saved, " <>
          "uploaded, imported or kept: ChatGPT fills `files` for you, and one call takes up " <>
          "to 20 files, so import a whole Library selection in a single call. Existing " <>
          "files are never replaced (a taken name is reported), executables are refused, " <>
          ".md and .canvas too (use create_note or write_note), and plan limits apply. " <>
          "The reply gives each file's status after a few seconds; " <>
          "if some are still importing, call it again with the same files to get the " <>
          "result. Clients that cannot fill `files` from the chat (anything but ChatGPT) " <>
          "must call upload_attachment instead, which gives the user a link to upload " <>
          "from their device.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "files" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => 20,
            "items" => @chat_file_item,
            "description" => "The chat or Library files to import"
          },
          "folder" => %{
            "type" => "string",
            "description" =>
              "Vault folder the files go into, e.g. \"Inbox/From ChatGPT\". An empty " <>
                "string means the vault root."
          }
        },
        "required" => ["files", "folder"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{"type" => "string", "description" => "Folder the files go into"},
          "done" => %{
            "type" => "boolean",
            "description" =>
              "false while any file is still importing: call again with the same files"
          },
          "files" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "file_id" => %{"type" => "string"},
                "name" => %{"type" => ["string", "null"]},
                "status" => %{
                  "type" => "string",
                  "description" =>
                    "committed, sealing (stored, finishing in the background), pending, " <>
                      "waiting, or why it was refused"
                }
              },
              "required" => ["file_id", "status"]
            }
          }
        },
        "required" => ["folder", "done", "files"]
      },
      handler: &Handlers.handle("import_chat_files", &1, &2, &3)
    }
  end

  defp move_attachment_def do
    %{
      name: "move_attachment",
      description:
        "Move or rename a single attachment (image, PDF, or other binary file) to " <>
          "a new path. Syncs to all connected Obsidian devices. The file's content " <>
          "is unchanged; only its path moves.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "old_path" => %{"type" => "string", "description" => "Current path of the attachment"},
          "new_path" => %{"type" => "string", "description" => "New path for the attachment"}
        },
        "required" => ["old_path", "new_path"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "old_path" => %{"type" => "string"},
          "new_path" => %{"type" => "string"}
        },
        "required" => ["old_path", "new_path"]
      },
      handler: &Handlers.handle("move_attachment", &1, &2, &3)
    }
  end

  defp delete_attachment_def do
    %{
      name: "delete_attachment",
      description:
        "Delete a single attachment (image, PDF, or other binary file) by path: it " <>
          "moves to trash, " <>
          @trash_window <>
          " Syncs the delete to all connected Obsidian devices. Deleting a path " <>
          "with no attachment succeeds and reports deleted: false. For notes use " <>
          "delete_note; to remove a whole folder use delete_folder.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Path of the attachment to delete"}
        },
        "required" => ["path"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "path" => %{"type" => "string"},
            "deleted" => %{"type" => "boolean"}
          }
          |> Map.merge(@undo_properties),
        "required" => ["path", "deleted", "delete_op_id", "restorable_until"]
      },
      handler: &Handlers.handle("delete_attachment", &1, &2, &3)
    }
  end

  defp restore_deleted_def do
    %{
      name: "restore_deleted",
      description:
        "Undo a delete_item call: everything it removed comes back at its old path. Skips and lists items whose path is taken or trash time has passed, and any attachment stored under a .md or .canvas name. Safe to repeat.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "op_id" => %{
            "type" => "string",
            "description" => "delete_op_id from delete_item"
          }
        },
        "required" => ["op_id"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" =>
          %{
            "notes" => %{"type" => "integer", "description" => "Notes restored"},
            "folders" => %{"type" => "integer", "description" => "Empty folders restored"},
            "attachments" => %{"type" => "integer", "description" => "Attachments restored"},
            "skipped" => %{
              "type" => "array",
              "description" =>
                "Items not restored and why: path_taken (another file holds the path), " <>
                  "expired (past trash retention), unavailable (attachment bytes already " <>
                  "reaped), changed (the item changed since the delete), conflict (a file " <>
                  "left under a moved folder holds the path; retry), note_path (an attachment " <>
                  "stored under a .md or .canvas name), unreadable",
              "items" => %{
                "type" => "object",
                "properties" => %{
                  "path" => %{"type" => "string"},
                  "id" => %{"type" => "string"},
                  "kind" => %{"type" => "string"},
                  "reason" => %{"type" => "string"}
                },
                "required" => ["kind", "reason"]
              }
            }
          }
          |> Map.merge(@index_delay_properties),
        "required" => ["notes", "folders", "attachments", "skipped"]
      },
      handler: &Handlers.handle("restore_deleted", &1, &2, &3)
    }
  end
end
