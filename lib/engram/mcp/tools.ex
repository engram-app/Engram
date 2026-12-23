defmodule Engram.MCP.Tools do
  @moduledoc """
  MCP tool definitions — name, description, inputSchema, handler.
  Each tool maps to a handler function in Engram.MCP.Handlers.
  """

  alias Engram.MCP.Handlers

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
          required(:handler) => (map(), map(), map() ->
                                   {:ok, String.t()}
                                   | {:ok, String.t(), map()}
                                   | {:error, String.t()})
        }

  # Tools that do NOT operate on a single vault's contents, so they take no
  # `vault_id`: `list_vaults` spans all of them, `set_vault` has its own, and
  # `probe_chat_file` reads no vault and must match OpenAI's example exactly.
  @vault_scoping_exempt ~w(list_vaults set_vault send_feedback probe_chat_file)

  # MCP is stateless HTTP JSON-RPC: there is no session to hold an "active vault"
  # between tool calls, so every vault-scoped tool advertises an optional
  # `vault_id`. Injected here (not hand-written per tool) so new tools inherit it.
  # Deliberately NOT `"format" => "uuid"`: the field accepts a vault NAME too,
  # and advertising a uuid format makes strict clients reject a valid name
  # before it ever reaches us.
  @vault_id_property %{
    "type" => "string",
    "description" =>
      "Target vault: its name (e.g. \"Engram\") or its UUID. REQUIRED when you own " <>
        "more than one vault; the server keeps no active-vault state between calls, so " <>
        "it must be passed on every vault-scoped call. Omit only if you have a single " <>
        "vault. Call list_vaults if a name does not resolve."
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
          "Use get_notes to read the note until search finds it"
    },
    "search_note" => %{
      "type" => "string",
      "description" => "When search will see this change; use get_notes until then"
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
    "send_feedback" => {"Send Feedback", false, true, false},
    "set_vault" => {"Check Vault", true, false, true},
    "search_notes" => {"Search Notes", true, false, true},
    "list_tags" => {"List Tags", true, false, true},
    "list_fields" => {"List Fields", true, false, true},
    "list_folders" => {"List Folders", true, false, true},
    "list_folder" => {"List Folder Contents", true, false, true},
    "create_folder" => {"Create Folder", false, false, true},
    "suggest_folder" => {"Suggest Folder", true, false, true},
    "get_note" => {"Read Note", true, false, true},
    "get_notes" => {"Read Notes", true, false, true},
    "create_note" => {"Create Note", false, false, false},
    "write_note" => {"Write Note", false, true, true},
    "append_to_note" => {"Append to Note", false, false, false},
    "edit_note" => {"Edit Note", false, true, false},
    "patch_note" => {"Find and Replace in Note", false, true, false},
    "update_section" => {"Replace Note Section", false, true, true},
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
    "create_upload_link" => {"Create Upload Link", false, false, false},
    # Not read-only: it imports the chat's files into the vault (spec
    # 2026-12-18 section 7). Idempotent: the same files again report the
    # first import's status instead of importing twice; never overwrites.
    "import_chat_files" => {"Import Chat Files", false, false, true},
    # Read-only: the P5 probe stores nothing and fetches nothing; it only
    # echoes the shape of the `files` argument ChatGPT sends.
    "probe_chat_files" => {"Probe Chat Files", true, false, true},
    "probe_chat_file" => {"Probe Chat File", true, false, true}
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
      list_tags_def(),
      list_fields_def(),
      list_folder_def(),
      create_folder_def(),
      suggest_folder_def(),
      get_notes_def(),
      create_note_def(),
      write_note_def(),
      append_to_note_def(),
      edit_note_def(),
      rename_note_def(),
      rename_folder_def(),
      delete_note_def(),
      delete_folder_def(),
      move_attachment_def(),
      delete_attachment_def(),
      restore_deleted_def(),
      get_attachment_upload_target_def(),
      get_attachment_download_target_def(),
      create_upload_link_def(),
      import_chat_files_def(),
      probe_chat_files_def(),
      probe_chat_file_def(),
      send_feedback_def()
    ]
    |> Enum.map(&(&1 |> with_vault_id() |> with_annotations()))
  end

  # Retired tool names that stay CALLABLE (clients cache tools/list and our own
  # skills call them by name) but are no longer listed. Each keeps its old
  # handler and schemas, so an old call behaves exactly as before. Remove an
  # alias only after 60 days AND 30 consecutive days of zero calls:
  #   sum by (tool) (increase(engram_prom_ex_mcp_tool_total{env="prod",tool="<old>"}[30d]))
  @retired %{
    "get_note" => "get_notes",
    "list_folders" => "list_folder",
    "patch_note" => "edit_note",
    "update_section" => "edit_note",
    "set_vault" => "list_vaults"
  }

  @spec aliases() :: [tool_def()]
  def aliases do
    [get_note_def(), list_folders_def(), patch_note_def(), update_section_def(), set_vault_def()]
    |> Enum.map(fn tool ->
      tool = tool |> with_vault_id() |> with_annotations()
      Map.put(tool, :deprecated_for, Map.fetch!(@retired, tool.name))
    end)
  end

  @spec all_callable() :: [tool_def()]
  def all_callable, do: list() ++ aliases()

  @doc """
  The exact `tools/list` payload: what `McpController` serves and what
  `mix engram.mcp.tools_json` snapshots for TDQS. One function so the two
  cannot drift.
  """
  @spec wire_list() :: [map()]
  def wire_list, do: wire_list(&listed?/1)

  @doc """
  `wire_list/0` over the tools whose name `listed?` accepts. The snapshot
  (`mix engram.mcp.tools_json`) passes `&(not dark?(&1))`: it cannot read
  runtime flags, and a dark tool must not reach a published listing.
  """
  @spec wire_list((String.t() -> boolean())) :: [map()]
  def wire_list(listed?) do
    list()
    |> Enum.filter(&listed?.(&1.name))
    |> Enum.map(fn t ->
      base = %{
        "name" => t.name,
        "title" => t.title,
        "description" => t.description,
        "inputSchema" => wire_schema(t),
        "annotations" => t.annotations
      }

      # Only for converted tools (#1660). An `outputSchema` a tool cannot
      # honour is worse than none: a client generates types from it.
      base =
        case t[:outputSchema] do
          nil -> base
          schema -> Map.put(base, "outputSchema", schema)
        end

      case wire_meta(t.name) do
        nil -> base
        meta -> Map.put(base, "_meta", meta)
      end
    end)
  end

  # OpenAI's example has no top-level `additionalProperties`, and this probe
  # exists to be that example. An unknown key is still refused on the call.
  defp wire_schema(%{name: "probe_chat_file"} = t), do: t.inputSchema
  defp wire_schema(t), do: Map.put(t.inputSchema, "additionalProperties", false)

  # MCP Apps (spec 2026-12-18 section 6.1): the tool names the `ui://`
  # resource a host renders inline with its result. Hosts without MCP Apps
  # ignore it and show the text, which carries the link. Only while the
  # widget flag is on; the snapshot never lists the tool, so never reads it.
  defp wire_meta("create_upload_link") do
    if Engram.Attachments.UploadLinks.enabled?(:widget),
      do: %{"ui" => %{"resourceUri" => Engram.MCP.Resources.app_uri()}}
  end

  # ChatGPT's `openai/fileParams` (spec 2026-12-18 section 7.2): ChatGPT
  # fills the named argument with `{download_url, file_id}` objects for files
  # in the chat or the user's Library. Other hosts ignore the key.
  defp wire_meta(name) when name in ~w(import_chat_files probe_chat_files),
    do: %{"openai/fileParams" => ["files"]}

  defp wire_meta("probe_chat_file"), do: %{"openai/fileParams" => ["file"]}

  defp wire_meta(_name), do: nil

  # Tools behind a default-off flag: unlisted while it is off (their handler
  # refuses a direct call too).
  @dark ~w(create_upload_link import_chat_files probe_chat_files probe_chat_file)

  @doc "Whether `name` is listed only while its feature flag is on."
  @spec dark?(String.t()) :: boolean()
  def dark?(name), do: name in @dark

  defp listed?("create_upload_link"), do: Engram.Attachments.UploadLinks.enabled?()
  # The import and the probes are never listed together: until
  # `OPENAI_FILE_HOSTS` is set every pull is refused, so only the probes (which
  # measure the argument shape and the download host) are offered; after it,
  # only the import.
  defp listed?("import_chat_files"),
    do:
      Engram.Attachments.RemoteImport.enabled?() and
        Engram.Attachments.RemoteFetch.allowed_hosts() != []

  defp listed?(name) when name in ~w(probe_chat_files probe_chat_file),
    do:
      Engram.Attachments.RemoteImport.enabled?() and
        Engram.Attachments.RemoteFetch.allowed_hosts() == []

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
      "description" =>
        "Optional: limit the search to a single vault, by name (e.g. \"Engram\") or " <>
          "UUID. Omit to search across ALL your vaults. Call list_vaults to see them."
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
        "List your vaults with their IDs, names and slugs. Call this first when you own " <>
          "more than one vault: every other vault-scoped tool needs a vault_id (a name or ID " <>
          "from this list) to know which vault to act on. search_notes without one searches " <>
          "all vaults.",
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
        "Send feedback to the Engram team: a bug, an idea, something confusing, something " <>
          "that works well, or a capability Engram lacks. Use it when the user asks to send " <>
          "feedback, or on your own when an Engram tool failed, gave a poor result, or could " <>
          "not do what was needed. Never include note content, note titles, file paths or " <>
          "personal data: describe the problem in general terms.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "message" => %{
            "type" => "string",
            "minLength" => 1,
            "maxLength" => 2_000,
            "description" => "What happened or what you wish Engram did, with no note content."
          },
          "category" => %{
            "type" => "string",
            "enum" => ~w(bug idea confusing love missing_capability),
            "description" => "missing_capability when Engram has no tool for what was needed."
          },
          "initiated_by" => %{
            "type" => "string",
            "enum" => ~w(user model),
            "description" => "user if the user asked to send this, model if you chose to."
          },
          "tool_name" => %{
            "type" => "string",
            "description" => "The Engram tool this is about, if any."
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
      description:
        "Search your personal knowledge base. Finds relevant notes using semantic " <>
          "search. Searches across ALL your vaults by default; pass vault_id to limit " <>
          "to one. Omit query to list the most recently updated notes instead (filters " <>
          "still apply). Pass " <>
          "similar_to with a note path, instead of query, to find notes like that one. " <>
          "Use when the user asks about their notes, vault, knowledge, or memory.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" =>
              "Natural language search query. Omit, or leave empty, to list the most " <>
                "recently updated notes that match the filters."
          },
          "similar_to" => %{
            "type" => "string",
            "description" =>
              "Path of a note, e.g. \"Projects/Alpha.md\": return notes similar to it, using " <>
                "its stored embedding (no query needed). Do not combine with query. The note " <>
                "itself is excluded; filters still apply."
          },
          "limit" => %{
            "type" => "integer",
            "description" => "Maximum number of results (1-20, default 5)",
            "default" => 5,
            "minimum" => 1
          },
          "tags" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Optional list of tags to filter by"
          },
          "folder" => %{
            "type" => "string",
            "description" =>
              "Optional folder path to scope the search to. With no query, the folder " <>
                "and all its subfolders. With a query, the folder and all its subfolders " <>
                "for notes the search index has already upgraded, and only notes directly " <>
                "in this folder for the rest, until the upgrade finishes."
          },
          "type" => %{
            "type" => "string",
            "description" =>
              "Optional frontmatter type to filter by (e.g. 'Playbook', 'Reference'); case-insensitive"
          },
          "fields" => %{
            "type" => "array",
            "description" =>
              "Optional filters on any frontmatter key, all must match: user-added keys " <>
                "and the built-in status, author, reviewed_by, source, project, type, tags " <>
                "(exact) and created, updated, reviewed, expires, due, priority (range). " <>
                "op: eq, in (a list, at most 100), gt/gte/lt/lte (numbers or ISO dates), " <>
                "after/before (ISO dates; a bare date is the whole UTC day). A quoted " <>
                "number is text. created/updated fall back to the note's real times when " <>
                "the key is missing. A key no note has is an error.",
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
            "description" =>
              "Only notes created at/after this ISO 8601 datetime (frontmatter created/date)"
          },
          "created_before" => %{
            "type" => "string",
            "description" => "Only notes created at/before this ISO 8601 datetime"
          },
          "updated_after" => %{
            "type" => "string",
            "description" =>
              "Only notes updated at/after this ISO 8601 datetime (frontmatter timestamp/modified; " <>
                "without one, the file's modified time rounded up to the hour). " <>
                "Because that fallback rounds up, it can be up to an hour ahead, so " <>
                "updated_before set to now can leave out notes edited in the current hour."
          },
          "updated_before" => %{
            "type" => "string",
            "description" =>
              "Only notes updated at/before this ISO 8601 datetime (frontmatter timestamp/modified; " <>
                "without one, the file's modified time rounded up to the hour). " <>
                "Because that fallback rounds up, it can be up to an hour ahead, so " <>
                "updated_before set to now can leave out notes edited in the current hour."
          },
          "mode" => %{
            "type" => "string",
            "enum" => ["hybrid", "keyword", "vector"],
            "description" =>
              "Retrieval mode (default hybrid). Use 'keyword' for exact terms, " <>
                "identifiers, code, or error strings; 'vector' for purely " <>
                "conceptual/semantic queries; 'hybrid' (default) blends both.",
            "default" => "hybrid"
          },
          "diversity" => %{
            "type" => "number",
            "minimum" => 0,
            "maximum" => 1,
            "description" =>
              "Result diversity (0 = most relevant, default tuned per plan; 1 = most varied). " <>
                "Uses Maximal Marginal Relevance to reduce redundancy among results."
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
    range = fn type ->
      %{
        "type" => ["object", "null"],
        "properties" => %{"min" => %{"type" => type}, "max" => %{"type" => type}},
        "required" => ["min", "max"]
      }
    end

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
            "items" => %{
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
                "date_range" =>
                  Map.put(range.("string"), "description", "ISO dates or datetimes (UTC)"),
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

  defp list_folder_def do
    %{
      name: "list_folder",
      description:
        "List the notes, attachments, and subfolders directly inside one folder. Pass " <>
          "an empty string for the vault root. Set recursive: true to list every " <>
          "descendant folder (with note counts) instead of just the direct ones. To see " <>
          "every folder in the vault with counts call list_folder with recursive: true " <>
          "on the root. Notes come in pages: when next_cursor is not null, call again with " <>
          "that cursor for more. To find notes by content use search_notes.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "folder" => %{
            "type" => "string",
            "description" => "Folder path (e.g. \"Health\") or \"\" for root. Defaults to root."
          },
          "recursive" => %{
            "type" => "boolean",
            "description" =>
              "List every descendant folder, not just direct subfolders. Defaults to false."
          },
          "cursor" => %{
            "type" => "string",
            "description" =>
              "next_cursor from the previous call, to get the next page of notes. Omit for the first page. Keep following until next_cursor is null."
          },
          "limit" => %{
            "type" => "integer",
            "description" =>
              "Notes per page. Defaults to #{Engram.Batch.page_default()}, at most #{Engram.Batch.page_max()}."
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
              "Pass as cursor to list the next page of notes; null on the last page. Attachments and subfolders are returned on the first page only."
          },
          "truncated" => %{
            "type" => "boolean",
            "description" =>
              "True while more notes remain (next_cursor is not null): this page is not the whole folder."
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
        "hash get_notes returns). Pass it to write_note as base_hash so the write refuses " <>
        "if the note changed since. Null for a section or outline read: the hash would " <>
        "name the whole note, not the part returned. Missing after a write that kept " <>
        "another value for a property than the text you sent: read the note before you " <>
        "replace it again."
  }

  # The optional compare-and-swap guard edit_note and append_to_note take
  # (#2480). write_note's own is required to replace, so it says so itself.
  @edit_base_hash_prop %{
    "type" => "string",
    "description" =>
      "Optional content_hash from your get_notes read of this note. If the note changed " <>
        "since, nothing is written and you get a version_conflict: call get_notes again " <>
        "and retry with the new content_hash. Pass it when your change depends on what " <>
        "you read."
  }

  # The base_hash sentence both optional-base tools end their description with
  # (#2506), so an agent knows it can send one and where it comes from.
  @edit_base_hash_hint " Optional base_hash: pass the content_hash from your get_notes read, " <>
                         "and if the note changed since, nothing is written; read it again and retry."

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

  defp get_notes_def do
    %{
      name: "get_notes",
      description:
        "Retrieve the full content of multiple notes in one call (1-20 paths). " <>
          "Also reads a single note: pass one path. " <>
          "Use to inventory a folder (list_folder then get_notes) or to read a batch " <>
          "of search results without N round-trips. Missing paths are reported inline. " <>
          "To save tokens on long notes, pass outline: true for the heading list only, or " <>
          "section with one path to read just that heading's section. Pass include_links: " <>
          "true to also get, per note, the notes linking to it, the notes and attachments " <>
          "it links to, and its links that point at no existing note or attachment. " <>
          "Backlinks, and links on section or outline reads, trail an edit: typically " <>
          "under 15 s after an MCP or API write, up to about a minute after a web or live edit. " <>
          "Notice: from 2027-01-15 at the earliest, the default reply will carry each note once, " <>
          "as text. Scripts that read structuredContent should pass format: \"json\" now.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "paths" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" =>
              "Note paths to read (max 20), e.g. [\"Health/A.md\", \"Health/B.md\"]"
          },
          "section" => %{
            "type" => "string",
            "description" =>
              "Heading text without the # prefix, e.g. \"Todo\". Returns only that section " <>
                "(heading line included, subsections included). One path only."
          },
          "outline" => %{
            "type" => "boolean",
            "default" => false,
            "description" =>
              "true returns each note's headings (level and text) instead of its content"
          },
          "include_links" => %{
            "type" => "boolean",
            "default" => false,
            "description" =>
              "true adds backlinks, outgoing, attachments and unresolved link lists to each found note"
          },
          "format" => %{
            "type" => "string",
            "enum" => ["both", "text", "json"],
            "default" => "both",
            "description" =>
              "How the reply carries the notes. both (today's default): the text block and " <>
                "structuredContent each hold every note body. text: bodies in the text block only, " <>
                "about half the bytes; structuredContent keeps each note's other fields " <>
                "(no content or outline). " <>
                "json: bodies in structuredContent only, plus a one-line text note. " <>
                "From 2027-01-15 at the earliest the default becomes text; pass json to keep " <>
                "reading structuredContent."
          }
        },
        "required" => ["paths"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "notes" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                # A batch that resolves SOME of its paths succeeded, so a miss
                # is data here rather than an error the way it is in get_note.
                # Only `path` and `found` are guaranteed on a miss.
                "found" => %{"type" => "boolean"},
                "path" => %{"type" => "string", "description" => "Vault-relative path"},
                "title" => %{"type" => ["string", "null"]},
                "folder" => %{"type" => "string"},
                "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
                "content" => %{
                  "type" => "string",
                  "description" => "Absent when outline: true or format: \"text\" was requested"
                },
                "content_hash" => @content_hash_prop,
                "outline" => %{
                  "type" => "array",
                  "description" =>
                    "Only with outline: true; replaces content. Absent when error is set " <>
                      "or format: \"text\" was requested",
                  "items" => %{
                    "type" => "object",
                    "properties" => %{
                      "level" => %{"type" => "integer"},
                      "heading" => %{"type" => "string"}
                    },
                    "required" => ["level", "heading"]
                  }
                },
                "error" => %{
                  "type" => "string",
                  "description" =>
                    "Content or outline absent. With outline: true, the outline could not be " <>
                      "computed: server busy, the call ran out of time, the note is too complex " <>
                      "to parse, parsing failed, or the note has invalid UTF-8. Otherwise the " <>
                      "call's 4 MB content budget was spent by earlier notes: fetch this one " <>
                      "in its own call"
                },
                "backlinks" => %{
                  "type" => "array",
                  "items" => %{"type" => "string"},
                  "description" => "Paths of notes linking to this one (include_links)"
                },
                "outgoing" => %{
                  "type" => "array",
                  "items" => %{"type" => "string"},
                  "description" => "Paths of notes this one links to (include_links)"
                },
                "attachments" => %{
                  "type" => "array",
                  "items" => %{"type" => "string"},
                  "description" =>
                    "Paths of attachments this one links to or embeds (include_links). " <>
                      "Not readable with get_notes"
                },
                "unresolved" => %{
                  "type" => "array",
                  "items" => %{"type" => "string"},
                  "description" => "Link targets that match no note or attachment (include_links)"
                },
                "links_truncated" => %{
                  "type" => "boolean",
                  "description" =>
                    "true if backlinks, outgoing, attachments, or unresolved was cut off at " <>
                      "the cap (include_links)"
                }
              },
              "required" => ["path", "found"]
            }
          }
        },
        "required" => ["notes"]
      },
      handler: &Handlers.get_notes_wire(&1, &2, &3)
    }
  end

  defp create_note_def do
    %{
      name: "create_note",
      description:
        "Create a new note with automatic folder placement. " <>
          "If suggested_folder is omitted, the note is placed automatically. " <>
          "Never overwrites: fails if a note already exists at the resulting path.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "title" => %{"type" => "string", "description" => "Title for the new note"},
          "content" => %{"type" => "string", "description" => "Markdown content"},
          "suggested_folder" => %{
            "type" => "string",
            "description" => "Only set when user explicitly named a folder"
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
        "Replace a note's entire content, or create the note if it does not exist. " <>
          "Saves, indexes for search, and syncs to Obsidian. Overwrites whatever the note held. " <>
          "To add text without touching existing content use append_to_note. To change one " <>
          "passage, or one heading's section, use edit_note. To create a " <>
          "note with no risk of overwriting an existing one use create_note; create_note " <>
          "takes a title and picks the folder, not a path. Replacing a note that exists " <>
          "REQUIRES base_hash: read it with get_notes and pass its content_hash. Without " <>
          "one, or if the note changed since your read, nothing is written and you get a " <>
          "version_conflict, so another client's edit is never erased.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Full path for the note (e.g. \"Health/New Note.md\")"
          },
          "content" => %{"type" => "string", "description" => "Full markdown content"},
          "base_hash" => %{
            "type" => "string",
            "description" =>
              "content_hash from your get_notes read of this note. Required when the note " <>
                "exists; omit only to create a new note. If the note changed since, nothing " <>
                "is written and you get a version_conflict: read it again and retry."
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
        "Add text to the end of a note. Existing text is kept. If the note does not exist " <>
          "it is created with a `# <name>` title line first. Use for logs, journals and " <>
          "running lists. Set position to start to insert at the top (after any " <>
          "frontmatter) instead. " <>
          "To change existing text use edit_note. To replace the whole note use write_note." <>
          @edit_base_hash_hint,
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Full path for the note"},
          "text" => %{"type" => "string", "description" => "Text to append"},
          "position" => %{
            "type" => "string",
            "enum" => ["end", "start"],
            "default" => "end",
            "description" =>
              "end (default) appends; start inserts at the top, after any frontmatter"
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
        "Change part of an existing note. mode replace_text finds exact text and replaces " <>
          "it (first occurrence by default); mode replace_section replaces everything under " <>
          "one heading; mode insert_section adds content under a heading, at the start or " <>
          "end of that section, keeping what is there. Fails without writing if the text or " <>
          "heading is not found, if expected_replacements does not match, or if base_hash is " <>
          "given and the note changed since that read. To add text at " <>
          "the top or bottom of the note use append_to_note. To rewrite the whole note use write_note." <>
          @edit_base_hash_hint,
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Path of the note, e.g. \"Projects/Alpha.md\""
          },
          "mode" => %{
            "type" => "string",
            "enum" => ["replace_text", "replace_section", "insert_section"],
            "description" => "replace_text, replace_section or insert_section"
          },
          "find" => %{
            "type" => "string",
            "description" => "replace_text only: exact text to find"
          },
          "replace" => %{
            "type" => "string",
            "description" => "replace_text only: text to put in its place"
          },
          "occurrence" => %{
            "type" => "integer",
            "description" => "replace_text only: 0 = first (default), 1 = second, -1 = all",
            "default" => 0,
            "minimum" => -1
          },
          "expected_replacements" => %{
            "type" => "integer",
            "description" =>
              "replace_text only: fail without writing unless exactly this many are replaced"
          },
          "heading" => %{
            "type" => "string",
            "description" =>
              "replace_section and insert_section: heading text without the # prefix"
          },
          "content" => %{
            "type" => "string",
            "description" =>
              "replace_section: new content for under the heading; insert_section: content to add"
          },
          "level" => %{
            "type" => "integer",
            "description" => "replace_section and insert_section: heading level 1-6 (default 2)",
            "default" => 2,
            "minimum" => 1,
            "maximum" => 6
          },
          "position" => %{
            "type" => "string",
            "enum" => ["start", "end"],
            "default" => "end",
            "description" =>
              "insert_section only: start (directly under the heading) or end (default; after " <>
                "the section's last line, including its subsections)"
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
          "using the credential already authorizing this connection: one raw request " <>
          "for small files, a resumable parts protocol above max_body_bytes, and " <>
          "direct-to-storage for large files when offered. The bytes " <>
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
          "url" => %{"type" => "string"},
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
              "When offered: start URL of direct-to-storage uploads for large files"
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
          "vault path, with its size and type. Returns how to fetch the file yourself " <>
          "using the credential already authorizing this connection; the server " <>
          "returns the original bytes. The bytes do not pass through this tool.",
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
          "url" => %{"type" => "string", "description" => "GET this; streams the raw bytes"},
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
          "must call create_upload_link instead, which gives the user a link to upload " <>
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

  defp probe_chat_files_def do
    %{
      name: "probe_chat_files",
      description:
        "Diagnostic for Engram's ChatGPT file import, used only when the user asks to " <>
          "probe chat files. It downloads and stores nothing: it reports the field names " <>
          "and the download host of the `files` ChatGPT fills in, so the import can be " <>
          "configured. To actually save files, call import_chat_files.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "files" => %{
            "type" => "array",
            "items" => @chat_file_item,
            "description" => "The files the user attached"
          }
        },
        "required" => ["files"]
      },
      outputSchema: %{
        "type" => "object",
        "properties" => %{
          "items" => %{"type" => "integer", "description" => "How many files were passed"},
          "hosts" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "The download hosts seen"
          },
          "fields" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Field names and types per file (no values)"
          }
        },
        "required" => ["items", "hosts", "fields"]
      },
      handler: &Handlers.handle("probe_chat_files", &1, &2, &3)
    }
  end

  # The same probe over the one input shape OpenAI documents in full: a single
  # required `file` behind a `$ref`. If ChatGPT fills this and not `files`, our
  # schema is at fault; if it fills neither, ChatGPT is.
  defp probe_chat_file_def do
    %{
      probe_chat_files_def()
      | name: "probe_chat_file",
        description:
          "Diagnostic for Engram's ChatGPT file import, used only when the user asks to " <>
            "probe a chat file. Reports the format of one user-provided file without " <>
            "downloading or storing it.",
        inputSchema: %{
          "type" => "object",
          "$defs" => %{"OpenAIFile" => @chat_file_item},
          "properties" => %{"file" => %{"$ref" => "#/$defs/OpenAIFile"}},
          "required" => ["file"]
        },
        handler: &Handlers.handle("probe_chat_file", &1, &2, &3)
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
        "Undo a delete_note, delete_folder or delete_attachment call: pass the " <>
          "delete_op_id it returned and everything that call removed comes back at its " <>
          "old path, while still in trash. An item whose path is now taken by another " <>
          "file, or whose trash window has passed, is skipped and listed, as is an " <>
          "attachment stored under a .md or .canvas name. Safe to repeat: " <>
          "a second call restores nothing more. Refused if restoring would pass a plan limit.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "op_id" => %{
            "type" => "string",
            "description" => "The delete_op_id a delete tool returned"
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
