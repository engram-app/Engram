defmodule Engram.MCP.Handlers do
  @moduledoc """
  MCP tool handler implementations.
  Each function takes (user, vault, args) and returns a markdown-formatted string.
  """

  alias Engram.Attachments.{Direct, DownloadCopies, UploadLinks, Uploads}
  alias Engram.Folders.{Children, Rows}
  alias Engram.JsonStrings
  alias Engram.KeywordStore.Shadow.Opens

  alias Engram.MCP.{
    BulkProperties,
    FieldTable,
    FolderOverview,
    NotesPage,
    Page,
    ParseGate,
    Sections,
    ToolError,
    VaultIndex
  }

  alias Engram.{Crypto, Notes, Pager, Repo, Search, Vaults}
  alias Engram.Notes.{Frontmatter, FrontmatterEdit, TitleHeading, VaultScanCache}
  alias Engram.Workers.EmbedNote
  alias EngramWeb.Endpoint

  # Values shown per property in the text of `list_fields`.
  @text_values 10

  # #1710: every MCP note write is the "mcp" history actor. The
  # HandlersWriteActorTest counts that every upsert_note call passes this.
  @too_large "note would exceed the maximum size of 10MB"
  @write_opts [actor: "mcp"]

  @fields_hint ~s(Filter with search_notes `fields`: [{"key": <field>, "op": "eq" | "in" | "gt" | ) <>
                 ~s("gte" | "lt" | "lte" | "after" | "before", "value": ...}].)

  # -- Vault tools --

  # `vaults` is pre-scoped by the controller to the set THIS credential can use
  # (OAuth binding + API-key restrictions), so we never advertise a vault the
  # caller can't actually read or write (#729).
  @restore_retry "The restore stopped partway. What it brought back is kept. " <>
                   "restore_deleted is safe to call again with the same op_id: it only " <>
                   "restores what is still in trash."

  @key_retry "Your encryption key could not be loaded just now. This is temporary. "

  # True wherever the key failed: before anything was restored, or partway.
  @restore_key_retry @key_retry <>
                       "What was not restored is still in trash. Try again in a minute with " <>
                       "the same op_id."

  # A folder is deleted in steps, so the key can also fail partway.
  @delete_folder_key_retry @key_retry <>
                             "What was not deleted is still there. Try again in a minute."

  @doc """
  What a tool call says when the user's DEK could not be loaded or created, so
  the tool never ran. Only a transient failure is worth a retry.
  """
  @spec key_unavailable(term()) :: String.t()
  def key_unavailable(reason) do
    if Crypto.transient_dek_error?(reason),
      do: @key_retry <> "Nothing was changed. Try again in a minute.",
      else: "Encryption key unavailable (#{Crypto.format_dek_error(reason)})"
  end

  @doc "`key_unavailable/1` for a tool that commits in steps, when the key was lost partway."
  @spec key_lost(term()) :: String.t()
  def key_lost(reason) do
    if Crypto.transient_dek_error?(reason),
      do:
        @key_retry <>
          "Part of it may already be applied. Check the result, then try again in a minute.",
      else: key_unavailable(reason)
  end

  def handle("list_vaults", _user, vaults, _args) when is_list(vaults) do
    # Structured as well as rendered (#1660). The empty case still carries
    # `vaults: []` rather than dropping the key — the outputSchema requires it,
    # and a client generating types from the schema would break on its absence.
    text =
      if vaults == [] do
        "No vaults are accessible with this connection."
      else
        Enum.map_join(vaults, "\n", fn v ->
          default = if v.is_default, do: " (default)", else: ""
          desc = if v.description, do: ": #{v.description}", else: ""
          "- **#{v.name}**#{default} (ID: #{v.id})#{desc}#{sync_blocked_note(v)}"
        end)
      end

    {:ok, text, %{"vaults" => Enum.map(vaults, &vault_payload/1)}}
  end

  # `accessible` is the credential-scoped vault set (see the controller's
  # dispatch_tool). set_vault does NOT persist anything — MCP is stateless — so
  # it only validates the id against what this credential can reach and echoes
  # the id to thread on subsequent calls. It must never confirm a vault outside
  # the accessible set (#729).
  def handle("set_vault", _user, accessible, args) when is_list(accessible) do
    case args["vault_id"] do
      nil ->
        {:ok,
         "MCP keeps no active-vault state between calls. Pass `vault_id` on each " <>
           "vault-scoped tool call to target a vault. Call list_vaults to see the IDs.",
         %{"vault" => nil}}

      vault_id ->
        # `filter`, not `find`: two accessible vaults can share a display name
        # (#1665), and confirming the first would echo a UUID the caller did not
        # ask for. Every vault here is already scope-filtered, so naming the
        # candidates leaks nothing this connection cannot already list.
        case vaults_matching_ref(accessible, vault_id) do
          [] ->
            {:error,
             "Vault not found or not accessible: #{vault_id}. Call list_vaults to see the " <>
               "vaults this connection can use."}

          [_, _ | _] = many ->
            {:error,
             "#{length(many)} vaults are named #{vault_id}: " <>
               "#{Enum.map_join(many, ", ", &to_string(&1.id))}. Pass one of those UUIDs, " <>
               "or a slug; slugs are unique."}

          [v] ->
            {:ok,
             "Vault **#{v.name}** (ID: #{v.id}) is valid. Pass vault_id=\"#{v.id}\" on each " <>
               "tool call to target it; MCP stores no active vault between calls.",
             %{"vault" => vault_payload(v)}}
        end
    end
  end

  # -- Read tools --

  # Cross-vault default (no vault_id given): search every vault the credential
  # can reach at once and label each hit with its vault so the caller can follow
  # up (e.g. get_note) against the right one. `allow_cross_vault` bypasses the
  # Pro billing gate — multi-vault search is the MCP default on every tier
  # (product decision 2026-07-10).
  #
  # `vault_ids` is the privacy boundary, not an optimization: it becomes an
  # any-match Qdrant vault filter over exactly `vaults`, so a credential scoped
  # to a SUBSET can search that subset without seeing the vaults it was scoped
  # away from (#729). Without it `vault: nil` would drop the vault clause
  # entirely and search everything the user owns.
  def handle("search_notes", user, {:cross_vault, vaults}, args) do
    names = Map.new(vaults, &{to_string(&1.id), &1.name})

    opts = Keyword.merge(build_search_opts(args), cross_vault_opts(vaults))

    case search_kind(args) do
      {:ok, :recent} ->
        limit = max(1, min(args["limit"] || 5, 20))

        vaults
        |> Enum.flat_map(fn v ->
          {:ok, notes} = Notes.list_recent_notes(user, v, limit)
          Enum.map(notes, &{&1, v})
        end)
        |> Enum.sort_by(fn {n, _v} -> n.updated_at end, {:desc, DateTime})
        |> Enum.take(limit)
        |> render_recent(names)

      {:ok, :filter} ->
        filtered(user, vaults, args, names)

      {:ok, :query} ->
        render_search(Search.search(user, nil, args["query"], opts), names, args["query"])

      {:ok, :similar} ->
        path = args["similar_to"]

        with {:ok, note} <- similar_source(user, vaults, path),
             {:ok, ids} <- stored_points(note, path) do
          render_similar(Search.similar(user, nil, ids, opts), names, note, path)
        end

      {:error, _} = err ->
        err
    end
  end

  def handle("search_notes", user, vault, args) do
    case search_kind(args) do
      {:ok, :recent} ->
        {:ok, notes} = Notes.list_recent_notes(user, vault, max(1, min(args["limit"] || 5, 20)))
        render_recent(Enum.map(notes, &{&1, vault}), %{})

      {:ok, :filter} ->
        filtered(user, [vault], args, %{})

      {:ok, :query} ->
        render_search(
          Search.search(user, vault, args["query"], build_search_opts(args)),
          %{},
          args["query"]
        )

      {:ok, :similar} ->
        path = args["similar_to"]

        with {:ok, note} <- similar_source(user, [vault], path),
             {:ok, ids} <- stored_points(note, path) do
          render_similar(
            Search.similar(user, vault, ids, build_search_opts(args)),
            %{},
            note,
            path
          )
        end

      {:error, _} = err ->
        err
    end
  end

  # Account-wide (vault-exempt): `_vaults` is the credential's vault list.
  # Shares the web/plugin hourly budget and the `user_feedback` event.
  def handle("send_feedback", user, _vaults, args) do
    by = if args["initiated_by"] == "model", do: :model, else: :user

    cond do
      not Engram.Feedback.collected?() ->
        {:error,
         "This Engram server is self-hosted and does not collect feedback. Report issues at " <>
           "https://github.com/engram-app/Engram/issues"}

      not Engram.Feedback.allow?(user, by) ->
        {:error, "Feedback limit reached for this hour. Try again later."}

      true ->
        case Engram.Feedback.submit(user, "general", Map.put(args, "source", "mcp")) do
          :ok -> {:ok, "Feedback sent. Thank you.", %{"status" => "sent"}}
          {:error, :empty_message} -> {:error, "message must not be blank"}
          {:error, reason} -> {:error, "Invalid feedback: #{reason}"}
        end
    end
  end

  def handle("list_tags", user, vault, _args) do
    {:ok, tags} = Notes.list_tags_with_counts(user, vault)

    text =
      if tags == [] do
        "No tags found."
      else
        ["| Tag | Count |", "|-----|-------|"]
        |> Kernel.++(Enum.map(tags, fn t -> "| #{t.name} | #{t.count} |" end))
        |> Enum.join("\n")
      end

    # The empty case keeps the key rather than dropping it — see the same note
    # on list_vaults. A client generating types from the schema breaks on a
    # missing `tags`, and empty is the common first-run state.
    {:ok, text, %{"tags" => Enum.map(tags, &tag_json/1)}}
  end

  def handle("list_fields", user, vault, _args) do
    {:ok, fields} = Engram.Notes.FieldCatalog.list(user, vault)

    text =
      if fields == [] do
        "No fields found. Fields appear once notes with frontmatter have been indexed."
      else
        ["| Field | Kinds | Notes | Range | Top values |", "|---|---|---|---|---|"]
        |> Kernel.++(Enum.map(fields, &FieldTable.row(&1, @text_values)))
        |> Kernel.++(["", @fields_hint])
        |> Enum.join("\n")
      end

    {:ok, text, %{"fields" => Enum.map(fields, &field_json/1), "filterable" => true}}
  end

  # Tags and frontmatter fields as one list, so one cap and one cursor cover
  # both: the tags come first, then the fields.
  def handle("list_properties", user, vault, args) do
    scope = Pager.scope(:list_properties, user, vault)

    case Pager.decode(scope, args["cursor"]) do
      {:ok, offset} ->
        {:ok, tags} = Notes.list_tags_with_counts(user, vault)
        {:ok, fields} = Engram.Notes.FieldCatalog.list(user, vault)

        rows =
          Enum.map(tags, &{:tag, "| #{FieldTable.cell(&1.name)} | #{&1.count} |", tag_json(&1)}) ++
            Enum.map(fields, &{:field, FieldTable.row(&1, @text_values), field_json(&1)})

        {page, next} =
          Page.take(rows, offset || 0, fn {_kind, row, json} ->
            # Plus the newline and the comma between rows.
            byte_size(row) + byte_size(Engram.Json.encode!(json)) + 2
          end)

        next = next && Pager.encode(scope, next)

        {tag_rows, field_rows} = Enum.split_with(page, &(elem(&1, 0) == :tag))

        text =
          [
            table("| Tag | Notes |\n|---|---|", tag_rows),
            table(
              "| Field | Kinds | Notes | Range | Top values |\n|---|---|---|---|---|",
              field_rows
            ),
            next && "More remain. Call again with cursor: #{next}"
          ]
          |> Enum.reject(&is_nil/1)
          |> Enum.join("\n\n")

        {:ok, if(text == "", do: "No tags or fields found.", else: text),
         %{
           "tags" => Enum.map(tag_rows, &elem(&1, 2)),
           "fields" => Enum.map(field_rows, &elem(&1, 2)),
           "next_cursor" => next
         }}

      {:error, :invalid_cursor} ->
        ToolError.error(
          :invalid_cursor,
          "unknown cursor: pass next_cursor exactly as returned, or leave it out to start over"
        )
    end
  end

  def handle("list_folders", user, vault, _args) do
    {:ok, counts} = all_folders(user, vault)
    folders = Enum.sort(counts)

    text =
      if folders == [] do
        "No folders found."
      else
        ["| Folder | Notes |", "|--------|-------|"]
        |> Kernel.++(
          Enum.map(folders, fn {folder, count} ->
            "| #{folder_label(folder)} | #{count} |"
          end)
        )
        |> Enum.join("\n")
      end

    # `folder` carries the RAW path, not the "(root)" label the table shows:
    # it is the value a client passes back to list_folder, and "(root)" is not
    # a folder. The label stays in the text rendering only.
    structured =
      Enum.map(folders, fn {folder, count} -> %{"folder" => folder, "count" => count} end)

    {:ok, text, %{"folders" => structured}}
  end

  def handle("setup_index", user, vault, args) do
    if VaultIndex.enabled?(),
      do: folder_overview(user, vault, args["folder"] || ""),
      else: {:error, "setup_index is not available on this server"}
  end

  def handle("list_folder", user, vault, args) do
    folder = Rows.normalize(args["folder"] || "")
    recursive? = args["recursive"] || false

    # Attachments come first (by id), then the subfolders (by a hash of their
    # path), then the notes (by id; `limit` applies to them). One reply holds
    # what fits in `Page.max_bytes/0`. A cursor names the last entry sent, never
    # a count, so an entry added or removed between pages moves no other one.
    scope = Pager.scope({:folder_extras, NotesPage.hash("#{recursive?}:#{folder}")}, user, vault)

    with {:ok, extras, next} <- folder_extras(user, vault, folder, recursive?, args, scope),
         {:ok, notes, next} <- folder_notes(user, vault, folder, args, extras, next) do
      atts = for {{:attachment, _}, a} <- extras, do: a
      folders = for {{:folder, _}, f} <- extras, do: f
      render_folder({:ok, notes, atts, Enum.sort_by(folders, & &1["folder"]), next}, folder)
    else
      {:error, :invalid_cursor} ->
        ToolError.error(:invalid_cursor, "Invalid cursor: restart list_folder without one.")

      error ->
        render_folder(error, folder)
    end
  end

  def handle("create_folder", user, vault, %{"folder" => folder}) when is_binary(folder) do
    # Same path as POST /folders: one budget, and a broadcast only when this
    # call created or undeleted the marker.
    case Engram.Folders.create_markers(user, vault, [folder]) do
      {:ok, %{folders: [%{name: name}]}} ->
        {:ok, "Created folder: #{name}", %{"folder" => name}}

      {:ok, %{reason: reason}} ->
        {:error, Engram.Folders.refusal_message(reason)}

      {:error, {:rate_limited, retry_after_ms}} ->
        {:error,
         "rate limited: too many folder creates, retry after " <>
           "#{EngramWeb.Plugs.Halt.retry_after_seconds(retry_after_ms)}s"}

      {:error, atom} when is_atom(atom) ->
        {:error, "Failed: #{atom}"}

      {:error, _other} ->
        {:error, "Failed to create folder."}
    end
  end

  def handle("suggest_folder", user, vault, args) do
    description = args["description"] || ""
    limit = max(1, min(args["limit"] || 5, 10))

    case Search.search(user, vault, description, limit: 10, diversity: 0, surface: "mcp") do
      # A spent budget is a plan limit, not an empty vault. Without this the
      # refusal fell into the catch-all and reported "No folders found", which
      # tells the caller to give up rather than to upgrade.
      {:error, :search_cap_exceeded, cap} ->
        search_cap_error(cap)

      {:error, :search_busy} ->
        search_busy_error()

      {:ok, results} ->
        suggestions =
          results
          |> folder_counts()
          |> Enum.take(limit)
          |> Enum.with_index(1)
          |> Enum.map(fn {{folder, count}, rank} ->
            %{"rank" => rank, "folder" => folder, "count" => count}
          end)

        text =
          if suggestions == [] do
            "No folders found. The vault may be empty."
          else
            ["| Rank | Folder | Notes |", "|------|--------|-------|"]
            |> Kernel.++(
              Enum.map(suggestions, fn s ->
                "| #{s["rank"]} | #{folder_label(s["folder"])} | #{s["count"]} |"
              end)
            )
            |> Enum.join("\n")
          end

        {:ok, text, %{"suggestions" => suggestions}}

      # Was a catch-all that swallowed every search ERROR into "No folders
      # found. The vault may be empty." — an outage rendered as a fact about
      # the vault, which tells the caller to give up rather than retry.
      {:error, reason} ->
        case Search.input_error_message(reason, "description") do
          nil -> log_and_error("suggest_folder", reason, "Folder suggestion unavailable.")
          message -> {:error, message}
        end
    end
  end

  def handle("get_note", user, vault, args) do
    source_path = args["source_path"] || ""

    case Notes.get_note(user, vault, source_path) do
      {:ok, note} ->
        {:ok, format_get_note(note), note_payload(note)}

      # Was `{:ok, "Note not found: ..."}`. The caller named one specific note;
      # not having it is a failed call, not a result. `get_notes` below is the
      # batch case and keeps per-path `found` flags instead, because a batch
      # that resolves some of its paths did succeed.
      {:error, :not_found} ->
        ToolError.error(:note_not_found, "Note not found: #{source_path}")
    end
  end

  def handle(tool, user, vault, args) when tool in ~w(read_notes get_notes),
    do: get_notes(user, vault, args, :plain)

  # -- Write tools --

  def handle("create_note", user, vault, args) do
    title = title(args)

    if String.ends_with?(title, ".canvas") do
      ToolError.error(
        :invalid_arguments,
        "create_note makes markdown notes only (it appends .md). " <>
          "Use write_note with path \"#{title}\" and a JSON canvas body."
      )
    else
      create_markdown_note(user, vault, args, title)
    end
  end

  def handle("write_note", user, vault, args) do
    path = mcp_path(args["path"])
    content = args["content"] || ""

    # Same ceiling the REST upsert enforces with a 413, declared once in
    # `Notes` so the two transports cannot drift. Checked in the body, not a
    # guard: a guard cannot call a remote function.
    # Was `{:ok, "Error: note exceeds maximum size of 10MB"}` — a refusal whose
    # own text said "Error:" while the envelope said success.
    if byte_size(content) > Notes.max_note_bytes() do
      ToolError.error(:note_too_large, "note exceeds maximum size of 10MB")
    else
      stored = Notes.PathSanitizer.sanitize(path)
      result = write_whole(user, vault, path, content, args["base_hash"])
      structured = with_served_hash(result, %{"path" => stored}, content)

      upsert_reply(
        result,
        [
          ok: written_text("Note saved: #{stored}", structured),
          conflict: "Note changed on the server, retry: #{stored}",
          deleted: "Note was deleted: #{stored}",
          error: "Failed to save note: #{stored}"
        ],
        structured
      )
    end
  end

  def handle("append_to_note", user, vault, args) do
    path = mcp_path(args["path"])
    text = args["text"] || ""

    # Refused up front: append_or_create/6 looks the path up raw, then
    # sanitized, and creates at the sanitized form, which would turn an
    # outside path (`file:/x`) into a vault one (`file/x`).
    with {:ok, position} <- resolve_append_position(args["position"]),
         {:ok, _stored} <- note_path(path) do
      # The frontmatter-misparse guard runs INSIDE rebuild, so it checks the
      # content rmw_upsert actually rebuilds from (the locked row's).
      rebuild = fn content ->
        case guard_start_frontmatter_safety(position, content, text) do
          :ok -> place_text(content, text, position)
          {:error, _msg} = error -> error
        end
      end

      # One transaction (re-entrant inside the MCP request's): a miss returns
      # with the vault lock held, so the create below cannot race another.
      Repo.with_tenant!(user.id, fn ->
        append_or_create(user, vault, path, text, rebuild, rmw_opts(args))
      end)
    end
  end

  def handle("patch_note", user, vault, args) do
    path = mcp_path(args["path"])
    find = args["find"] || ""
    replace = args["replace"] || ""
    occurrence = args["occurrence"] || 0

    patch_text(
      user,
      vault,
      path,
      %{find: find, replace: replace, occurrence: occurrence},
      nil,
      "patch_note",
      rmw_opts(args)
    )
  end

  def handle("update_section", user, vault, args) do
    path = mcp_path(args["path"])
    heading = args["heading"] || ""
    new_content = args["content"] || ""
    level = args["level"] || 2

    replace_section(
      user,
      vault,
      path,
      heading,
      new_content,
      level,
      "update_section",
      rmw_opts(args)
    )
  end

  @text_params ~w(find replace occurrence expected_replacements old_text new_text)
  @section_params ~w(heading content level)

  def handle("edit_note", user, vault, %{"mode" => mode} = args) do
    path = mcp_path(args["path"])

    with :ok <- reject_other_mode(args, mode) do
      run_edit(user, vault, path, mode, args)
    end
  end

  # Many notes: a preview first, then each written by the clauses below.
  def handle("update_frontmatter", user, vault, %{"paths" => paths} = args)
      when is_list(paths) do
    paths = Enum.map(paths, &mcp_path/1)
    change = Map.take(args, ~w(set unset add remove))

    BulkProperties.run(
      user,
      vault,
      %{args | "paths" => paths},
      frontmatter_ops(args),
      fn path, hash ->
        one = Map.merge(change, %{"path" => path, "base_hash" => hash})
        handle("update_frontmatter", user, vault, one)
      end
    )
  end

  # With one path it would drop the check the caller asked for.
  def handle("update_frontmatter", _user, _vault, %{"preview_id" => id}) when is_binary(id),
    do: ToolError.error(:invalid_arguments, "preview_id goes with paths, as in the preview.")

  def handle("update_frontmatter", user, vault, args) do
    path = mcp_path(args["path"])

    if FrontmatterEdit.takes?(path),
      do: edit_frontmatter(user, vault, path, args),
      else: ToolError.error(:invalid_arguments, "This file has no properties: #{path}")
  end

  def handle("rename_note", user, vault, args) do
    old_path = args["old_path"] || ""
    new_path = mcp_path(args["new_path"])
    # Replies name the path rename_note stores and checks for conflicts.
    stored = Notes.PathSanitizer.sanitize(new_path)

    case rename_keeping_kind(user, vault, old_path, new_path) do
      {:error, :extension} ->
        ToolError.error(
          :invalid_arguments,
          "new_path must keep the note's extension, in the same case. Nothing was renamed."
        )

      {:ok, _note} ->
        {:ok, "Note renamed: #{old_path} -> #{stored}",
         %{"old_path" => old_path, "new_path" => stored}}

      {:error, :not_found} ->
        ToolError.error(:note_not_found, "Note not found: #{old_path}")

      {:error, :conflict} ->
        ToolError.error(:path_conflict, "Note rename conflict: #{stored} is already taken")

      # Outside the vault, else a reserved or oversized name (`check/1`).
      {:error, :invalid_path} ->
        message =
          if Notes.PathSanitizer.vault_path?(new_path),
            do: "Path not allowed (reserved name or too long): #{stored}",
            else: Notes.PathSanitizer.invalid_path_message()

        ToolError.error(:invalid_path, message)

      # Same catch-all as rename_folder below, and now load-bearing for a second
      # reason: rename_note/5 claims the path in the CRDT authority before
      # moving the row, so it can also surface :rotation_in_progress and
      # snapshot read/write failures. Without this clause every one of them is a
      # CaseClauseError → 500.
      {:error, reason} ->
        log_and_error("rename_note", reason, "Could not rename note: #{old_path}")
    end
  end

  def handle("rename_folder", user, vault, args) do
    old_folder = args["old_folder"] || ""
    new_folder = args["new_folder"] || ""

    case Engram.Folders.rename(user, vault, old_folder, new_folder) do
      # Nothing moved: no note, attachment or explicit folder at the path (a
      # bare derived row, or no folder at all). REST answers 404 here too.
      {:ok, %{notes: 0, attachments: 0, folders: 0}} ->
        ToolError.error(:folder_not_found, "Folder not found: #{old_folder}")

      {:ok, %{notes: n, attachments: a}} ->
        # Same sanitizer Folders.rename stored with; it succeeded there, so :ok.
        {:ok, stored} = Notes.PathSanitizer.sanitize_target(new_folder)

        {:ok,
         "Folder renamed: #{old_folder} -> #{stored} " <>
           "(#{n} notes, #{a} attachments updated)",
         %{
           "old_folder" => old_folder,
           "new_folder" => stored,
           "notes" => n,
           "attachments" => a
         }}

      {:error, :conflict} ->
        {:ok, stored} = Notes.PathSanitizer.sanitize_target(new_folder)

        # The target folder may be fine to merge into and one note or file in
        # the way (`Folders.rename/5`), so this never says only "exists".
        ToolError.error(
          :path_conflict,
          "Folder rename conflict: #{stored} already exists, or a note or file in " <>
            "#{old_folder} would land on a path that is already in use. Nothing was moved."
        )

      {:error, :invalid_path} ->
        ToolError.error(
          :invalid_path,
          "new_folder must be a non-empty path outside the folder being renamed"
        )

      # A refusal that clears on its own (`Folders.rename/5`); same meaning
      # as the web app's toast (frontend/src/api/queries.ts).
      {:error, :folder_unavailable} ->
        ToolError.error(
          :folder_unavailable,
          "Folder #{old_folder} cannot be moved right now (the server is still " <>
            "preparing it, or its notes changed during the move); try again shortly"
        )

      # Catch-all (Bug 2): Folders.rename can surface a non-:conflict
      # {:error, reason} (e.g. a crypto failure in the attachment leg). Without
      # this clause it CaseClauseError'd → 500.
      {:error, reason} ->
        log_and_error("rename_folder", reason, "Could not rename folder: #{old_folder}")
    end
  end

  def handle("delete_note", user, vault, args) do
    path = args["path"] || ""

    # The payload says whether anything was there; the call still succeeds on
    # a no-op, since an idempotent delete of an absent note is not a failure.
    # `delete_note_reporting/4` never decrypts, so a damaged note stays
    # deletable (the one case where you most want the delete to work).
    op = args[:op_id] || Ecto.UUID.generate()

    case Notes.delete_note_reporting(user, vault, path, op_id: op) do
      {:error, reason} ->
        log_and_error("delete_note", reason, key_unavailable(reason))

      found ->
        existed? = found == :deleted
        text = if existed?, do: "Note deleted: #{path}", else: "No note at: #{path}"
        deleted_result(user, text, %{"path" => path, "deleted" => existed?}, existed?, op)
    end
  end

  def handle("delete_folder", user, vault, args) do
    folder = args["folder"] || ""
    recursive = args["recursive"] == true

    if folder == "" do
      {:error, "Refusing to delete the vault root."}
    else
      op = args[:op_id] || Ecto.UUID.generate()

      case Engram.Folders.delete(user, vault, folder, recursive: recursive, op_id: op) do
        {:ok, %{notes: n, attachments: a}} ->
          # Same event as DELETE /folders/*path, on every success (0/0 included,
          # see FoldersController.delete_recursive/4): a cleared empty-folder
          # marker reports no counts, and peers only re-poll /folders/explicit.
          Engram.Folders.broadcast_batch(user, vault, %{op: "delete", folder: folder})

          counts =
            if n == 0 and a == 0, do: "", else: " (#{n} notes, #{a} attachments removed)"

          # Reported as restorable even at 0/0: the marker alone may have been
          # stamped, and restoring an op that stamped nothing is a no-op.
          deleted_result(
            user,
            "Folder deleted: #{folder}#{counts}",
            %{"folder" => folder, "notes" => n, "attachments" => a},
            true,
            op
          )

        # A refusal to act, not a completed delete. The caller must re-issue
        # with recursive: true, which it will not do if we report success.
        {:error, {:not_empty, %{notes: n, attachments: a}}} ->
          {:error,
           "Folder #{folder} contains #{n} notes and #{a} attachments. " <>
             "Pass recursive: true to delete them."}

        {:error, reason} ->
          message =
            if Crypto.transient_dek_error?(reason),
              do: @delete_folder_key_retry,
              else: "Could not delete folder: #{folder}"

          log_and_error("delete_folder", reason, message)
      end
    end
  end

  def handle("move_attachment", user, vault, args) do
    old_path = args["old_path"] || ""
    new_path = args["new_path"] || ""

    case Engram.Attachments.move_attachment(user, vault, old_path, new_path) do
      {:ok, _att} ->
        {:ok, "Attachment moved: #{old_path} -> #{new_path}",
         %{"old_path" => old_path, "new_path" => new_path}}

      {:error, :not_found} ->
        ToolError.error(:attachment_not_found, "Attachment not found: #{old_path}")

      {:error, :conflict} ->
        ToolError.error(:path_conflict, "Attachment already exists at: #{new_path}")

      # Plan gate, not a domain outcome: surface it as an MCP error so a client
      # can tell "your plan does not include this" from "that path is free".
      {:error, :feature_not_available} ->
        {:error, "attachments_enabled: not on your plan"}

      {:error, {:extension_not_allowed, ext}} ->
        {:error, "Executable file type not allowed: #{ext}"}

      {:error, :note_path} ->
        ToolError.error(
          :note_path,
          Engram.Attachments.note_path_message() <>
            " Use create_note or write_note for #{new_path}."
        )

      {:error, :invalid_path} ->
        ToolError.error(
          :invalid_path,
          "Path not allowed (reserved name or too long): #{new_path}"
        )

      # Catch-all (Bug 2): move_attachment's crypto `with` head can return an
      # arbitrary {:error, reason}; without this clause it CaseClauseError'd → 500.
      {:error, reason} ->
        log_and_error("move_attachment", reason, "Could not move attachment: #{old_path}")
    end
  end

  def handle("delete_attachment", user, vault, args) do
    raw = args["path"] || ""

    # Report the path the delete acts on (and the broadcast carries), not the
    # raw argument; "/" or ".." sanitize to the vault root and are refused.
    case Notes.PathSanitizer.sanitize(raw) do
      "" ->
        {:error, "path is required"}

      path ->
        # Same contract as delete_note: an absent path is a successful no-op,
        # and the payload says whether anything was there.
        op = args[:op_id] || Ecto.UUID.generate()

        case Engram.Attachments.delete_attachment_reporting(user, vault, raw, op_id: op) do
          :deleted ->
            # An undo leaves one at a note's path in the trash
            # (`Attachments.plan_restore/4`), so no undo is offered.
            restorable? = Engram.Attachments.note_path_gate(path) == :ok

            deleted_result(
              user,
              "Attachment deleted: #{path}" <>
                if(restorable?,
                  do: "",
                  else: "\nIt cannot be restored: " <> Engram.Attachments.note_path_message()
                ),
              %{"path" => path, "deleted" => true},
              restorable?,
              op
            )

          :absent ->
            deleted_result(
              user,
              "No attachment at: #{path}",
              %{"path" => path, "deleted" => false},
              false,
              op
            )

          {:error, reason} ->
            message =
              if Crypto.transient_dek_error?(reason),
                do: key_unavailable(reason),
                else: "Could not delete attachment: #{path}"

            log_and_error("delete_attachment", reason, message)
        end
    end
  end

  def handle("restore_deleted", user, vault, args) do
    case restore_op(user, vault, args["op_id"] || "") do
      {:ok, %{notes: n, folders: f, attachments: a, skipped: skipped}} ->
        skipped = Enum.map(skipped, &wire_skip/1)

        skip_text =
          case skipped do
            [] -> ""
            _ -> "\nNot restored: " <> Enum.map_join(skipped, ", ", &skip_label/1)
          end

        # An id that matches nothing cannot be told from a repeat of a finished
        # undo, which must stay safe: still a success, but never "Restored 0".
        done =
          if n + a + f == 0 and skipped == [],
            do:
              "Nothing restored: no deleted items in this vault match this op_id. It is wrong " <>
                "or from another vault, was already restored, or its trash time has passed.",
            else: "Restored #{n} notes, #{a} attachments and #{f} folders."

        reply =
          {:ok, done <> skip_text,
           %{"notes" => n, "folders" => f, "attachments" => a, "skipped" => skipped}}

        # A restored note re-embeds through the default settle: the delete
        # cleared its index (`Notes.restore_decrypted/2`).
        if n > 0, do: with_index_delay(reply, EmbedNote.settle_seconds()), else: reply

      {:error, :invalid_op_id} ->
        ToolError.error(:invalid_arguments, "op_id must be the delete_op_id a delete returned")

      {:error, {:limit_reached, :notes_cap, limit, _current}} ->
        ToolError.error(
          :notes_cap_exceeded,
          "notes_cap: restoring would pass your plan's limit of #{limit} notes. Delete " <>
            "notes, then restore again."
        )

      # `Folders.restore_op/3` refuses on the note cap or attachment storage.
      {:error, {:limit_reached, :attachment_bytes_cap, limit, _current}} ->
        {:error,
         "attachment storage: restoring would pass your plan's limit of " <>
           "#{div(limit, 1_048_576)} MB. Delete files, then restore again."}

      {:error, reason} ->
        message =
          if Crypto.transient_dek_error?(reason), do: @restore_key_retry, else: @restore_retry

        log_and_error("restore_deleted", reason, message)
    end
  end

  # A one-time upload link (spec 2026-12-18 section 4.2). `args[:issuer]` is
  # the calling credential, put there by `McpController` (never the
  # client): the link dies with that grant or API key.
  def handle("create_upload_link", user, vault, args) do
    opts = [
      max_files: args["max_files"],
      max_total_bytes: args["max_total_bytes"],
      issuer: args[:issuer]
    ]

    case UploadLinks.mint(user, vault, args["folder"], opts) do
      {:ok, %{token: token, link: link, folder: folder}} ->
        url = EngramWeb.FrontendUrl.url("/upload") <> "#" <> token
        expires = DateTime.to_iso8601(link.expires_at)

        where =
          if folder == "", do: "the root of #{vault.name}", else: "#{folder} in #{vault.name}"

        text = """
        #{upload_link_lead(url)}
        It works once and must be opened before #{Calendar.strftime(link.expires_at, "%H:%M")} UTC. \
        Files go to #{where} (at most #{link.max_files} files). Existing files are never \
        replaced. When the user is done, list_folder shows the new files.
        """

        structured = %{
          "url" => url,
          "expires_at" => expires,
          "folder" => folder,
          "max_files" => link.max_files,
          "max_bytes" => link.max_bytes
        }

        # MCP Apps (spec 2026-12-18 section 6.3): the widget takes the same
        # single-use token from the result `_meta` (for the view, not the
        # model); whichever surface the user opens first wins.
        if UploadLinks.enabled?(:widget),
          do: {:ok, text, structured, %{"engram.page/upload_link" => token}},
          else: {:ok, text, structured}

      {:error, :disabled} ->
        {:error,
         "Upload links are not available on this server. Call upload_attachment " <>
           "with source \"agent\" for the other way to upload."}

      {:error, :too_many_links} ->
        ToolError.error(
          :rate_limited,
          "Too many unused upload links are open (at most " <>
            "#{UploadLinks.max_unredeemed()}). Use one of them, or wait " <>
            "15 minutes for them to expire."
        )

      {:error, :invalid_path} ->
        ToolError.error(:invalid_path, "folder is not a valid vault folder")

      {:error, {:invalid, field}} ->
        ToolError.error(:invalid_arguments, "#{field} is out of range")

      {:error, reason} ->
        log_and_error(
          "create_upload_link",
          reason,
          "Could not create the upload link. Try again."
        )
    end
  end

  # The ChatGPT file import (spec 2026-12-18 section 7.2). ChatGPT fills
  # `files` from `_meta["openai/fileParams"]`; the pull runs in a job and
  # this answers each file's status after up to #{20} s. A repeat call with
  # the same files is how ChatGPT polls (and how fresh URLs reach a file that
  # ended `source_expired`). `args[:issuer]` is the calling credential, as
  # for `create_upload_link`.
  def handle("import_chat_files", user, vault, args) do
    alias Engram.Attachments.RemoteImport

    if RemoteImport.enabled?() do
      :ok = RemoteImport.record_shape(args["files"])

      with {:ok, files} <- RemoteImport.cast_files(args["files"]),
           {:ok, link} <-
             RemoteImport.start(user, vault, args["folder"], files, issuer: args[:issuer]) do
        names = Map.new(files, &{&1["file_id"], &1["name"]})
        statuses = await_import(user, vault, link, files)
        :ok = RemoteImport.mark_reported(user, link, Map.values(statuses))
        import_reply(import_folder(user, link, args["folder"]), files, names, statuses)
      else
        {:error, {:invalid, field}} ->
          ToolError.error(:invalid_arguments, "files: #{field} is missing or invalid")

        {:error, :links_refused} ->
          ToolError.error(
            :invalid_arguments,
            "files: no download_url is a ChatGPT file link this server accepts. " <>
              upload_link_pointer()
          )

        {:error, :invalid_path} ->
          ToolError.error(:invalid_path, "folder is not a valid vault folder")

        {:error, :too_many_links} ->
          ToolError.error(
            :rate_limited,
            "Too many chat imports are still running (at most " <>
              "#{UploadLinks.max_unredeemed()}). Wait for one to finish, then call " <>
              "import_chat_files again."
          )

        {:error, :disabled} ->
          {:error,
           "Importing chat files is not available on this server. " <> upload_link_pointer()}

        {:error, reason} ->
          log_and_error("import_chat_files", reason, "Could not start the import. Try again.")
      end
    else
      {:error, "Importing chat files is not available on this server. " <> upload_link_pointer()}
    end
  end

  # One tool for both ways in. The reply names its source: `url` and
  # `max_bytes` mean different things in the two, and the upload box renders
  # for "user" alone.
  def handle("upload_attachment", user, vault, args) do
    case args["source"] || "user" do
      "agent" ->
        {:ok, text, structured} = handle("get_attachment_upload_target", user, vault, %{})
        {:ok, text, Map.put(structured, "source", "agent")}

      "user" when is_map_key(args, "folder") ->
        case handle("create_upload_link", user, vault, args) do
          {:ok, text, structured} ->
            {:ok, text, Map.put(structured, "source", "user")}

          {:ok, text, structured, meta} ->
            {:ok, text, Map.put(structured, "source", "user"), meta}

          error ->
            error
        end

      "user" ->
        ToolError.error(:invalid_arguments, "folder is required; \"\" is the vault root")

      _ ->
        ToolError.error(:invalid_arguments, "source must be user or agent")
    end
  end

  def handle("get_attachment_upload_target", user, vault, _args) do
    base = EngramWeb.ApiUrl.base()
    max_bytes = render_limit(Engram.Billing.cap(user, :max_file_bytes))

    types =
      if Engram.Billing.attachments_all_types?(user),
        do: "any file type except executables (.exe, .sh, .dmg and similar)",
        else: "text/* only on this plan; no images, PDFs, audio or video"

    multipart? = Engram.Storage.adapter().multipart?()
    staged? = multipart? and Direct.staged_offered?()
    staged_max = Direct.staged_max_bytes(user)

    staged_files =
      if staged? do
        """
        PREFERRED for files of any size (from 1 byte): direct to storage, never through this server.
          1. POST #{base}/api/attachment-uploads/staged
             (json: path, size_bytes, optional mime_type, client_upload_id,
              part_sha256: base64 SHA-256 of each 8 MiB part, first parts only;
              a file up to 8 MiB is one part)
             -> 201 {upload_id, part_size, part_count, urls}
          2. PUT each url with exactly that part's bytes, headers
             content-length and x-amz-checksum-sha256 as signed (no auth header).
             More urls: POST #{base}/api/attachment-uploads/staged/<upload_id>/part-urls {parts: [{n, sha256}]}.
             Per part: openssl dgst -sha256 -binary | base64
          3. POST #{base}/api/attachment-uploads/staged/<upload_id>/complete -> 202 sealing (or 200 if identical).
             Poll GET #{base}/api/attachment-uploads/<upload_id> until committed.
          Up to #{staged_max} bytes. 429 too_many_uploads: DELETE any session you gave up on,
          then retry after the Retry-After seconds; after two 429s in a row use the fallback below.
          503 sealing_busy: nothing was stored. Wait the Retry-After seconds, then repeat
          step 1; do not use the fallback. Still busy after 5 tries: tell the user to try later.
          409 staged_unavailable, or a network error reaching the storage host:
          DELETE any open session and use the fallback for the file's size below.

        FALLBACK only, for the cases above that name it (never for 503 sealing_busy):

        """
      else
        ""
      end

    larger_files =
      if multipart? do
        """
        LARGER FILES (over #{Endpoint.max_body_bytes()} bytes): the parts protocol, same headers.
          1. POST #{base}/api/attachment-uploads  (json: path, size_bytes, optional mime_type)
             -> 201 {upload_id, part_size, part_count}. Use that part_size; do not choose your own.
          2. PUT #{base}/api/attachment-uploads/<upload_id>/parts/<n>  (n from 1,
             content-type: application/octet-stream). Every part is exactly part_size
             bytes except the last. Re-sending a part replaces it.
          3. POST #{base}/api/attachment-uploads/<upload_id>/complete
             -> 200 with the attachment. 409 missing_parts lists what to resend.
             Safe to retry: once committed, complete returns the same attachment.
          To resume after an interruption, GET #{base}/api/attachment-uploads/<upload_id>
          (returns done, part_count, part_size, completed), send the missing parts, then
          complete. completed: true means it already committed; complete again.
          DELETE the same URL to abandon an upload. Idle uploads expire after 24 hours.
        """
        |> String.trim_trailing()
      else
        "LARGER FILES (over #{Endpoint.max_body_bytes()} bytes): cannot be uploaded on this server " <>
          "(its storage backend has no resumable uploads)."
      end

    {:ok,
     """
     #{rest_transfer_preamble("uploaded", "Send", vault)}

     #{staged_files}SMALL FILES (up to #{Endpoint.max_body_bytes()} bytes): one raw request.
       POST #{base}/api/attachments?path=<vault-relative path>&mtime=<unix seconds>
       content-type: application/octet-stream
       body: the file bytes
       optional query: mime_type (inferred from the path extension when omitted)

     #{larger_files}

     limits for this account:
       max_bytes: #{max_bytes}
       allowed:   #{types}

     A 402 response means a plan limit was hit; the body names which one.
     422 note_path: .md and .canvas files are notes; use create_note or write_note instead.
     """,
     %{
       # Always the raw POST, though the prose leads with staged uploads when
       # on: a program that sends bytes here must never hit their JSON start.
       "url" => "#{base}/api/attachments",
       "method" => "POST",
       "max_body_bytes" => Endpoint.max_body_bytes(),
       "vault_id" => to_string(vault.id),
       # `max_bytes` renders as "unlimited" in the prose when the cap is
       # absent; the payload uses null rather than that string, so a client
       # comparing sizes never has to parse an English word.
       "max_bytes" => Engram.Billing.cap(user, :max_file_bytes),
       "all_types" => Engram.Billing.attachments_all_types?(user)
     }
     |> then(
       &if(multipart?, do: Map.put(&1, "uploads_url", "#{base}/api/attachment-uploads"), else: &1)
     )
     |> then(
       &if(staged?,
         do:
           Map.merge(&1, %{
             "staged_uploads_url" => "#{base}/api/attachment-uploads/staged",
             "staged_part_size" => Uploads.part_size(),
             "staged_min_bytes" => Direct.staged_min_bytes(),
             "staged_max_bytes" => staged_max
           }),
         else: &1
       )
     )}
  end

  # What only a direct answer has. `read_notes`, which has no output schema,
  # returns them.
  @direct_only ~w(credential expires_at fallback_url)

  def handle("get_attachment_download_target", user, vault, args) do
    case attachment_target(user, vault, args["path"], DownloadCopies.wait_deadline()) do
      {:preparing, text, retry_s} -> ToolError.preparing(text, retry_s)
      # Exactly the published fields (`Tools`); the text has the rest.
      {:ok, text, target} -> {:ok, text, Map.drop(target, @direct_only)}
      error -> error
    end
  end

  # Where to download the attachment at `path`: `{:ok, text, payload}`,
  # `{:preparing, text, seconds}` while a worker makes the direct copy (waited
  # for until `deadline`), or a tool error.
  defp attachment_target(user, vault, asked, deadline) do
    with path when path != "" <- Notes.PathSanitizer.sanitize(asked || ""),
         {:ok, %{} = att} <- Engram.Attachments.get_attachment_meta(user, vault, path),
         # The route answers a failed verify 410 blob_missing: no dead URL.
         # A pending one (`:verify_pending`) keeps its URL; the route says
         # when to retry.
         false <- Engram.Attachments.servable(att) == {:error, :unverified} do
      server_url =
        "#{EngramWeb.ApiUrl.base()}/api/attachments/#{Notes.PathSanitizer.url_encode(path)}?raw=1"

      payload = %{
        "url" => server_url,
        "method" => "GET",
        "path" => path,
        "vault_id" => to_string(vault.id),
        "size_bytes" => att.size_bytes,
        "mime_type" => att.mime_type
      }

      case DownloadCopies.request(user, vault, att, wait_until: deadline) do
        {:ready, %{url: url, expires_at: expires_at} = ready} ->
          payload =
            Map.merge(payload, %{
              "size_bytes" => ready.size_bytes,
              "mime_type" => ready.mime_type
            })

          {:ok, direct_target_text(url, expires_at, payload),
           Map.merge(payload, %{
             "url" => url,
             "credential" => "none",
             "expires_at" => DateTime.to_iso8601(expires_at),
             "fallback_url" => server_url
           })}

        {:preparing, retry_s} ->
          {:preparing,
           """
           The download of #{path} (#{att.size_bytes} bytes) is being prepared. \
           Make the same call again in #{retry_s} seconds to get its URL. \
           Only if it is still being prepared after 5 more calls, GET #{server_url} with the \
           headers "authorization: Bearer <the same token this MCP connection uses>" and \
           "x-vault-id: #{vault.id}".\
           """, retry_s}

        :server ->
          {:ok, server_target_text(server_url, att, vault), payload}
      end
    else
      "" ->
        {:error, "path is required"}

      {:ok, nil} ->
        ToolError.error(:attachment_not_found, "Attachment not found: #{asked}")

      true ->
        ToolError.error(
          :attachment_not_found,
          "Attachment content missing (its upload failed verification): #{asked}"
        )

      {:error, reason} ->
        log_and_error(
          "get_attachment_download_target",
          reason,
          "Could not look up attachment: #{asked}"
        )
    end
  end

  defp server_target_text(url, att, vault) do
    """
    #{rest_transfer_preamble("downloaded", "Fetch", vault)}

      GET #{url}

    The response body is the original file (size_bytes: #{att.size_bytes},
    mime_type: #{att.mime_type || "unknown"}). A Range header (bytes=N- or
    bytes=N-M) fetches part of it. A 503 verify_pending means the file is
    still being checked: retry after the Retry-After seconds.
    """
  end

  defp direct_target_text(url, expires_at, payload) do
    """
    Download the file straight from storage. The bytes never pass through the
    model. Send NO authorization header: the URL is the credential, so do not
    share it.

      GET #{url}

    The response body is the original file (size_bytes: #{payload["size_bytes"]},
    mime_type: #{payload["mime_type"] || "unknown"}). Start before #{DateTime.to_iso8601(expires_at)};
    after that make the same call again for a new URL. A Range header (bytes=N-
    or bytes=N-M) fetches part of it.

    FALLBACK only, when the storage host is unreachable or answers 403 or 404
    to a fresh URL:
      GET #{payload["url"]}
      authorization: Bearer <the same token this MCP connection uses>
      x-vault-id: #{payload["vault_id"]}
    """
  end

  defp create_markdown_note(user, vault, args, title) do
    content = args["content"] || ""

    {folder, unplaced_note} =
      case explicit_folder(args) ||
             Map.get_lazy(args, :placed_folder, fn ->
               auto_place_folder(user, vault, title, content)
             end) do
        :budget_spent ->
          {"",
           " (no folder was suggested because today's AI search limit is used up, " <>
             "so it is at the vault root)"}

        folder ->
          {folder, ""}
      end

    # The folder is cleaned like any folder target (`../x` lands in `x`); the
    # joined note path then has to pass the note-path rule in upsert_note.
    folder = Notes.PathSanitizer.sanitize(folder)
    # A title is prose, not a path: cleaned on its own (the `:` and `\` the
    # full-path sanitize dropped anyway) so `file:x` stays a vault name.
    filename = Notes.PathSanitizer.sanitize(String.replace(title, "/", "-") <> ".md")
    path = if folder != "", do: "#{folder}/#{filename}", else: filename

    content = TitleHeading.put(content, title)

    # create_note is advertised non-destructive, so it must never replace a note
    # at its derived path. Upsert sanitizes the path, so check the same form.
    # The check answers the common case with a clear message; `require_base`
    # closes the race where a concurrent create lands between check and write
    # (#2480): the loser gets the same answer instead of overwriting.
    # Replies name where the note lands, not the raw argument.
    stored = Notes.PathSanitizer.sanitize(path)

    if Notes.note_exists?(user, vault, stored) do
      path_conflict_error(stored)
    else
      result =
        Notes.upsert_note(
          user,
          vault,
          %{"path" => path, "content" => content, "mtime" => now()},
          [require_base: true] ++ @write_opts
        )
        |> case do
          {:error, :version_conflict, _note} -> path_conflict_error(stored)
          result -> result
        end

      structured = with_served_hash(result, %{"path" => stored}, content)

      upsert_reply(
        result,
        [
          ok: written_text("Note created: #{stored}#{unplaced_note}", structured),
          conflict: "Note changed on the server, retry: #{stored}",
          deleted: "Note was deleted: #{stored}",
          error: "Failed to create note: #{stored}"
        ],
        structured
      )
    end
  end

  # No "unknown tool" clause: `Tools.get/1` gates dispatch in mcp_controller.ex,
  # which answers -32602 for a name that has no definition, so nothing can reach
  # this module with a name it doesn't implement.

  # -- update_frontmatter --

  defp edit_frontmatter(user, vault, path, args) do
    ops = frontmatter_ops(args)

    rebuild = fn content ->
      with {:ok, text} <- FrontmatterEdit.apply(content, ops), do: text
    end

    result = rmw_upsert(user, vault, path, rebuild, rmw_opts(args))
    missing = {:error, {:note_not_found, "Note not found: #{path}"}}

    reply =
      upsert_reply(
        if(result == {:error, :not_found}, do: missing, else: result),
        [
          ok: "Frontmatter updated: #{path}",
          conflict: "Note changed concurrently; retry: #{path}",
          error: "Failed to update frontmatter: #{path}"
        ],
        %{"path" => path}
      )

    case {reply, result} do
      {{:ok, text, payload}, {:ok, %{content: content}}} when is_binary(content) ->
        {:ok, text, Map.put(payload, "frontmatter", FrontmatterEdit.properties(content))}

      _ ->
        reply
    end
  end

  defp frontmatter_ops(args) do
    %{
      set: args["set"] || %{},
      unset: args["unset"] || [],
      add: args["add"] || %{},
      remove: args["remove"] || %{}
    }
  end

  # -- list_fields --

  defp tag_json(tag), do: %{"name" => tag.name, "count" => tag.count}

  defp table(_head, []), do: nil
  defp table(head, rows), do: Enum.join([head | Enum.map(rows, &elem(&1, 1))], "\n")

  defp field_json(f) do
    range = fn
      nil -> nil
      r -> %{"min" => r.min, "max" => r.max}
    end

    %{
      "name" => f.name,
      "kinds" => f.kinds,
      "list" => f.list,
      "note_count" => f.note_count,
      "number_range" => range.(f.number_range),
      "date_range" => range.(f.date_range),
      "values" => Enum.map(f.values, &%{"value" => &1.value, "count" => &1.count})
    }
  end

  # -- edit_note (replaces patch_note / update_section) --

  defp reject_other_mode(args, "replace_text") do
    with :ok <- reject_params(args, @section_params, "replace_section or insert_section"),
         do: reject_params(args, ["position"], "insert_section")
  end

  defp reject_other_mode(args, "replace_section") do
    with :ok <- reject_params(args, @text_params, "replace_text"),
         do: reject_params(args, ["position"], "insert_section")
  end

  defp reject_other_mode(args, "insert_section"),
    do: reject_params(args, @text_params, "replace_text")

  defp reject_other_mode(_args, mode),
    do:
      {:error,
       "mode must be replace_text, replace_section or insert_section, got #{inspect(mode)}"}

  # A strict-schema client (OpenAI strict mode) sends every declared property
  # on every call, nulling out the ones it isn't using. `validate_tool_args/2`
  # already lets an explicit `null` through for an optional key, so `Map.has_key?`
  # alone treated that as a stray cross-mode param and edit_note would refuse
  # EVERY such call. Only a present, non-nil value from the other mode is
  # actually a mistake.
  defp reject_params(args, params, owner) do
    case Enum.find(params, &(Map.has_key?(args, &1) and not is_nil(Map.get(args, &1)))) do
      nil -> :ok
      p -> {:error, "#{p} is only valid with mode #{owner}"}
    end
  end

  defp run_edit(user, vault, path, "replace_text", args) do
    find = args["find"] || args["old_text"]
    replace = args["replace"] || args["new_text"]

    cond do
      is_nil(find) ->
        {:error, "find is required for mode replace_text"}

      not is_binary(find) ->
        {:error, "find must be a string"}

      not is_binary(replace) ->
        {:error, "replace is required for mode replace_text"}

      true ->
        user
        |> patch_text(
          vault,
          path,
          %{find: find, replace: replace, occurrence: args["occurrence"] || 0},
          args["expected_replacements"],
          "edit_note",
          rmw_opts(args)
        )
        |> tag_mode("replace_text", %{"heading" => nil})
    end
  end

  defp run_edit(user, vault, path, "replace_section", args) do
    cond do
      not is_binary(args["heading"]) ->
        {:error, "heading is required for mode replace_section"}

      not is_binary(args["content"]) ->
        {:error, "content is required for mode replace_section"}

      true ->
        user
        |> replace_section(
          vault,
          path,
          args["heading"],
          args["content"],
          args["level"] || 2,
          "edit_note",
          rmw_opts(args)
        )
        |> tag_mode("replace_section", %{"replacements" => nil})
    end
  end

  defp run_edit(user, vault, path, "insert_section", args) do
    level = args["level"] || 2

    cond do
      not is_binary(args["heading"]) ->
        {:error, "heading is required for mode insert_section"}

      not is_binary(args["content"]) or String.trim(args["content"]) == "" ->
        {:error, "content is required for mode insert_section"}

      level < 1 or level > 6 ->
        {:error, "level must be between 1 and 6"}

      true ->
        with {:ok, position} <- resolve_insert_position(args["position"]) do
          user
          |> insert_section(
            vault,
            path,
            {args["heading"], level, position, args["content"]},
            rmw_opts(args)
          )
          |> tag_mode("insert_section", %{"replacements" => nil})
        end
    end
  end

  defp resolve_insert_position(nil), do: {:ok, "end"}
  defp resolve_insert_position(p) when p in ["start", "end"], do: {:ok, p}
  defp resolve_insert_position(_), do: {:error, "position must be start or end"}

  # Through rmw_upsert: the rebuild runs against the authority (#1159) of the
  # locked row, and a missing heading refuses inside it, so nothing is written.
  defp insert_section(user, vault, path, {heading, _level, position, _text} = spec, rmw_opts) do
    case rmw_upsert(user, vault, path, inserted_section(spec), rmw_opts) do
      {:error, :not_found} ->
        ToolError.error(:note_not_found, "Note not found: #{path}")

      result ->
        upsert_reply(
          result,
          [
            ok: "Inserted at the #{position} of section '#{heading}' in #{path}",
            conflict: "Note changed concurrently; retry: #{path}",
            error: "Failed to update section in #{path}"
          ],
          %{"path" => path, "heading" => heading}
        )
    end
  end

  # The section insertion as a rebuild: the new text or `{:error, message}`.
  defp inserted_section({heading, level, position, text}) do
    gate = ParseGate.call_opts()

    fn current ->
      case Sections.insert(current, heading, level, position, text, gate) do
        {:ok, updated} ->
          updated

        {:error, reason} ->
          {:error, section_error(heading, reason)}

        :error ->
          ToolError.error(
            :section_not_found,
            "Heading not found: #{String.duplicate("#", level)} #{heading}"
          )
      end
    end
  end

  # Every fixable refusal from Engram.MCP.Sections, as the message the
  # caller sees. `line` is 0-indexed internally (Sections works in line
  # indices); report it 1-indexed, matching how a human (or Obsidian) counts.
  defp section_error(heading, {:hidden_heading, line}) do
    "Section '#{heading}' may run past line #{line + 1}, which looks like a heading but is " <>
      "hidden (by an unclosed code block, HTML block or %% comment); close it or edit with " <>
      "replace_text"
  end

  defp section_error(heading, :ambiguous),
    do: "Heading '#{heading}' matches several headings; pass the exact heading text"

  defp section_error(_heading, :busy),
    do: "The server is busy parsing other notes; try again shortly"

  defp section_error(_heading, reason) when reason in [:parse_timeout, :too_complex] do
    "This note is too complex to parse for section edits or outline; edit with replace_text " <>
      "or read it with read_notes without section/outline"
  end

  defp section_error(_heading, :deadline) do
    "This request ran out of time before this note could be parsed; try again shortly, " <>
      "or with fewer paths"
  end

  defp section_error(_heading, :parse_failed),
    do: "Parsing this note failed; edit with replace_text"

  defp section_error(_heading, :invalid_utf8),
    do: "This note contains invalid UTF-8; use edit_note replace_text"

  defp tag_mode({:ok, text, structured}, mode, blanks),
    do: {:ok, text, structured |> Map.merge(blanks) |> Map.put("mode", mode)}

  defp tag_mode(other, _mode, _blanks), do: other

  # Read the AUTHORITY, not the `notes.content` façade: the façade lags a doc
  # write until checkpoint, so patching from it can commit an older body and
  # drop edits made since (#1159).
  #
  # Both guards below are shared with the hidden `patch_note` alias, which
  # calls this function directly (bypassing run_edit's cond entirely). They
  # used to live only in run_edit, which left patch_note free to send the
  # same corrupting input:
  #   - `find == ""` passes is_binary and String.contains?/2 (every string
  #     contains ""), so do_replace/4 happily prepends (occurrence 0) or
  #     interleaves (occurrence -1) empty "replacements" and reports success —
  #     a write that corrupts the note while claiming to have worked.
  #   - `occurrence` has no schema minimum, so e.g. -2 reaches do_replace/4's
  #     second clause, where `Enum.take(parts, occurrence + 1)` gets a
  #     NEGATIVE count. Enum.take/drop silently read from the END of the list
  #     for a negative count instead of refusing, so the "replace" landed at
  #     the wrong position and the write reported success.
  defp patch_text(
         user,
         vault,
         path,
         %{find: find, replace: replace, occurrence: occurrence},
         expected,
         op,
         rmw_opts
       ) do
    cond do
      find == "" ->
        {:error, "find must not be empty for mode replace_text"}

      occurrence != -1 and occurrence < 0 ->
        {:error, "occurrence must be -1 (all) or 0 or greater"}

      true ->
        do_patch_text(user, vault, path, {find, replace, occurrence}, expected, op, rmw_opts)
    end
  end

  defp do_patch_text(user, vault, path, patch, expected, op, rmw_opts) do
    rebuild = fn current -> patched_text(current, path, patch, expected) end

    case rmw(user, vault, path, rebuild, rmw_opts) do
      {{:error, :not_found} = e, _} ->
        read_error(e, op, path)

      {{:error, {:authority, reason}}, _} ->
        read_error({:error, reason}, op, path)

      {result, count} ->
        upsert_reply(
          result,
          [
            ok: "Replaced #{count} occurrence(s) in #{path}",
            conflict: "Note changed concurrently; retry: #{path}",
            error: "Failed to patch note: #{path}"
          ],
          %{"path" => path, "replacements" => count}
        )
    end
  end

  # The patch as a rebuild: `{new_text, count}` or `{:error, message}`.
  defp patched_text(current, path, {find, replace, occurrence}, expected) do
    hits = count_matches(current, find, 0, 0)
    replaced = if occurrence == -1, do: hits, else: min(hits, 1)
    grown = byte_size(current) + replaced * (byte_size(replace) - byte_size(find))

    cond do
      # Nothing was replaced, so the patch did not happen. Was `:ok`.
      hits == 0 ->
        {:error, "Text not found in #{path}"}

      grown > Notes.max_note_bytes() ->
        {:error, @too_large}

      true ->
        {new_content, count} = do_replace(current, find, replace, occurrence)

        # `find` is present but the requested occurrence is past the last one,
        # so do_replace/4 returns the content untouched. Rewriting the note with
        # its own bytes and calling that success told the caller the patch
        # landed. Same rule as the "Text not found" branch above.
        cond do
          count == 0 ->
            {:error, "Occurrence #{occurrence} not found in #{path}"}

          is_integer(expected) and expected != count ->
            {:error,
             "expected #{expected} replacement(s), found #{count} in #{path}; nothing was changed"}

          true ->
            {new_content, count}
        end
    end
  end

  defp read_error({:error, :not_found}, _op, path),
    do: ToolError.error(:note_not_found, "Note not found: #{path}")

  defp read_error({:error, reason}, op, path),
    do: log_and_error(op, reason, "Could not read #{path}; retry")

  # Non-overlapping, left to right (String.split/2's count), without building
  # the parts: the size check runs before anything the size of the result.
  defp count_matches(content, find, from, n) do
    case :binary.match(content, find, scope: {from, byte_size(content) - from}) do
      {at, len} -> count_matches(content, find, at + len, n + 1)
      :nomatch -> n
    end
  end

  # Same authority rule as patch_text: section surgery against the stale
  # `notes.content` façade would rewrite the note from an older body (#1159).
  #
  # Shared with the hidden `update_section` alias, which calls this function
  # directly. The heading-match prefix used to clamp `level` to 1..6
  # (`max(1, min(level, 6))`) while the section-END scan below compared
  # against the RAW `level` — so level 0 (or > 6) never satisfied
  # `h_level <= level` for any real heading, the end of the section was never
  # found, and every following section got swallowed into the replacement.
  # Refusing the out-of-range level outright (before any heading search)
  # removes the mismatch instead of also clamping the end-scan to match.
  # The finder (`Engram.MCP.Sections.find/3`) is a CommonMark parser;
  # the level guard still refuses 0 or 7+ before any lookup.
  defp replace_section(_user, _vault, _path, _heading, _new_content, level, _op, _rmw_opts)
       when level < 1 or level > 6 do
    {:error, "level must be between 1 and 6"}
  end

  defp replace_section(user, vault, path, heading, new_content, level, op, rmw_opts) do
    rebuild = fn current -> replaced_section(current, heading, new_content, level) end

    case rmw(user, vault, path, rebuild, rmw_opts) do
      {{:error, :not_found} = e, _} ->
        read_error(e, op, path)

      {{:error, {:authority, reason}}, _} ->
        read_error({:error, reason}, op, path)

      {result, _} ->
        upsert_reply(
          result,
          [
            ok: "Section '#{heading}' updated in #{path}",
            conflict: "Note changed concurrently; retry: #{path}",
            error: "Failed to update section in #{path}"
          ],
          %{"path" => path, "heading" => heading}
        )
    end
  end

  # The section replacement as a rebuild: the new text or `{:error, message}`.
  defp replaced_section(current, heading, new_content, level) do
    case Sections.find(current, heading, level, ParseGate.call_opts()) do
      :error ->
        # The section was not updated, so this is not a success. Was `:ok`.
        ToolError.error(
          :section_not_found,
          "Heading not found: #{String.duplicate("#", level)} #{heading}"
        )

      {:error, reason} ->
        {:error, section_error(heading, reason)}

      # Defense in depth: a heading-shaped line inside the section is not a
      # heading in the parse (an unclosed block or %% comment hid it), so
      # `stop` may not be a real section boundary. Replacing through it
      # could silently delete what was hidden. Refuse; write nothing.
      {:ok, %{hidden_heading_at: line}} when is_integer(line) ->
        {:error, section_error(heading, {:hidden_heading, line})}

      {:ok, %{start: s, stop: e, span: span}} ->
        lines = String.split(current, "\n")
        replacement = String.trim_trailing(new_content, "\n")

        # `s + span` keeps the whole heading: span is 2+ for a setext
        # heading (every paragraph line plus the underline), 1 for ATX.

        final_content =
          (Enum.slice(lines, 0, s + span) ++
             [replacement] ++ Enum.drop(lines, e))
          |> Enum.join("\n")

        final_content
    end
  end

  # -- Public helpers --

  @doc """
  Build the keyword opts list for `Engram.Search.search/4` from MCP tool args.

  Assembles `:limit`, `:mode`, `:tags`, `:folder`, `:type`, the four date-bound
  opts (`:created_after`, `:created_before`, `:updated_after`,
  `:updated_before`), and (when given a number) `:diversity` from the raw args
  map. Absent or non-numeric `diversity` is omitted so the `SearchProfile`
  default applies. Date args are parsed as ISO 8601; a missing, non-string, or
  unparseable value is silently omitted rather than raising, since a bad MCP
  tool arg must not crash the call.
  """
  def build_search_opts(args) do
    limit = min(args["limit"] || 5, 20)
    # One parser with REST. Beside a query a param that does not parse is
    # dropped; a filter-only call refuses it (`search_kind/1`).
    {filters, _bad} = Search.filter_opts(args)
    opts = [limit: limit, mode: search_mode(args), surface: "mcp"] ++ filters

    if is_number(args["diversity"]),
      do: Keyword.put(opts, :diversity, args["diversity"]),
      else: opts
  end

  @doc "Search options that span exactly `vaults`, the credential's set."
  def cross_vault_opts(vaults),
    do: [
      cross_vault: true,
      allow_cross_vault: true,
      vault_ids: Enum.map(vaults, &to_string(&1.id))
    ]

  @doc "Map the MCP `mode` arg to a Search mode (unknown → :hybrid)."
  def search_mode(args), do: Search.parse_mode(args["mode"])

  # -- Private helpers --

  # The lookup hashes the path as given while a create stores it sanitized, so
  # `a/../b.md` missed the existing `a/b.md` and the create overwrote it with
  # only the appended text. Try the raw path first (rows stored before #2005
  # can be unsanitized), then the sanitized one, and create at the sanitized one.
  defp append_or_create(user, vault, raw, text, rebuild, rmw_opts) do
    path = Notes.PathSanitizer.sanitize(raw)

    found =
      Enum.reduce_while(Enum.uniq([raw, path]), {:error, :not_found}, fn p, miss ->
        case rmw_upsert(user, vault, p, rebuild, rmw_opts) do
          {:error, :not_found} -> {:cont, miss}
          result -> {:halt, {p, result}}
        end
      end)

    case found do
      {:error, :not_found} ->
        content = TitleHeading.for_new_path(path, text)

        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => path,
            "content" => content,
            "mtime" => now()
          },
          # The miss holds the vault lock, so this only guards the create
          # against a writer that does not take it (#2480, defence in depth).
          [require_base: true] ++ @write_opts
        )
        |> upsert_reply(
          [
            ok: "Note created: #{path}",
            conflict: "Note changed on the server, retry: #{path}",
            deleted: "Note was deleted: #{path}",
            error: "Failed to create note: #{path}"
          ],
          %{"path" => path, "created" => true}
        )

      # The write re-sanitizes a legacy row's path, so the note now lives at `path`.
      {_hit, result} ->
        upsert_reply(
          result,
          [
            ok: "Note appended to: #{path}",
            conflict: "Note changed concurrently; retry: #{path}",
            error: "Failed to append to note: #{path}"
          ],
          %{"path" => path, "created" => false}
        )
    end
  end

  @doc false
  # Read-modify-write through `Notes.rmw_note/5` (optimistic unlocked rebuild,
  # then a locked recompute if the row moved). `rebuild` receives the current
  # content and returns the new content (a binary), OR `{:error, reason}` to
  # refuse the write entirely: rmw_upsert returns that error as-is and writes
  # nothing. Returns `{:error, :not_found}` for a missing note, with the vault
  # lock held until the caller's transaction ends. `rmw_opts` (see rmw_opts/1)
  # carry the before_txn rebuild and the agent's base_hash. Public (doc: false)
  # for tests.
  def rmw_upsert(user, vault, path, rebuild, rmw_opts \\ []) do
    case rmw(user, vault, path, rebuild, rmw_opts) do
      {{:error, {:authority, reason}}, _} -> {:error, reason}
      {result, _meta} -> result
    end
  end

  # Every MCP read-modify-write goes through here. A `base_hash` the note no
  # longer matches refuses inside `Notes.rmw_note/5` (#2480), the one place it
  # is checked, against the same authority text the rebuild runs on.
  defp rmw(user, vault, path, rebuild, rmw_opts) do
    opts =
      Notes.put_base_hash_opt(
        [mtime: now(), rebuilt: rmw_opts[:rebuilt]],
        %{"base_hash" => rmw_opts[:base_hash]}
      )

    case Notes.rmw_note(user, vault, path, rebuild, opts ++ @write_opts) do
      {{:error, :stale_base}, _} -> {{:error, stale_base_error(path)}, nil}
      done -> done
    end
  end

  # The optional per-call rmw inputs from a tool's args: the rebuild
  # before_txn/4 prepared, and the agent's base_hash.
  defp rmw_opts(args), do: [rebuilt: args[:rmw_prepared], base_hash: args["base_hash"]]

  # No base_hash: creates a new note, and refuses to replace an existing one
  # (#2480). A second agent writing back an older read silently reverted
  # another client's edit; `require_base` refuses that in `Notes.upsert_note/4`.
  defp write_whole(user, vault, path, content, base_hash) when base_hash in [nil, ""] do
    case Notes.upsert_note(
           user,
           vault,
           %{"path" => path, "content" => content, "mtime" => now()},
           [require_base: true] ++ @write_opts
         ) do
      {:error, :version_conflict, _note} -> {:error, base_required_error(path)}
      result -> result
    end
  end

  # With base_hash: a read-modify-write that replaces the note only if its
  # CURRENT text (the authority, tail included) still hashes to the base the
  # agent read. Compared against the stored row's hash instead, a user edit
  # still in the tail would pass, and the replace would delete it.
  defp write_whole(user, vault, path, content, base_hash) do
    case rmw_upsert(user, vault, path, fn _current -> content end, base_hash: base_hash) do
      # The agent read a note that is gone or moved: same answer, re-read.
      {:error, :not_found} -> {:error, stale_base_error(path)}
      result -> result
    end
  end

  # #2486 fix-forward: the content_hash a client passes straight back as
  # base_hash, so an agent can rewrite the note it just wrote. It is
  # `served_hash`, what get_notes serves after the write: the written row's
  # hash, or on a no-op over a pending CRDT tail the hash of the view the
  # content already matched. The one exception is a live edit landing
  # between the merge and the commit; then this hash is older than the note,
  # and a write with it is refused, never applied. Read from the result, not
  # by reading the note again: the write path re-reads nothing after commit.
  #
  # Left out when a property of the stored text has another value than in the
  # text the agent sent (it left `.5` as an old note spelled it, and `'.5'` was
  # kept): sent again with this hash, its own text would change the property.
  # Without the hash the agent has to read the note first.
  defp with_served_hash({:ok, %{served_hash: hash} = note}, structured, sent)
       when is_binary(hash) do
    if is_nil(note.content) or Frontmatter.same_properties?(sent, note.content),
      do: Map.put(structured, "content_hash", hash),
      else: structured
  end

  defp with_served_hash(_result, structured, _sent), do: structured

  # In the text too: some clients (Gemini) do not read `structuredContent`, and
  # the next whole-note write needs the hash.
  defp written_text(text, %{"content_hash" => hash}),
    do: Enum.join([text | hash_lines(%{content_hash: hash})], "\n")

  defp written_text(text, _no_hash) do
    text <>
      ". A property in the saved note has another value than in the text you sent. " <>
      "Read it with read_notes before you replace it again."
  end

  defp stale_base_error(path) do
    {:version_conflict,
     "#{Notes.PathSanitizer.sanitize(path)} changed since you read it (base_hash no longer " <>
       "matches), so nothing was written. Call read_notes on it, apply your change to the " <>
       "content it returns, and retry with base_hash = the content_hash it returns. To " <>
       "change one section, use edit_note instead."}
  end

  defp path_conflict_error(stored),
    do:
      ToolError.error(
        :path_conflict,
        "A note already exists at #{stored}. Use read_notes to read it, or write_note " <>
          "to replace it, or pick a different title."
      )

  defp base_required_error(path) do
    {:version_conflict,
     "A note already exists at #{Notes.PathSanitizer.sanitize(path)}, so nothing was " <>
       "written: replacing it needs a base_hash. Retry write_note with base_hash = the " <>
       "note's content_hash, from read_notes or from the write_note/create_note reply that " <>
       "made it. To change one section, use edit_note instead."}
  end

  @doc false
  # Render Search.search/4 output for the search_notes tool. `names` maps
  # vault_id → vault name; when non-empty (cross-vault mode) each hit is labelled
  # with its vault so the caller knows which vault to act against. Public (doc:
  # false) so the vault-labelling can be unit-tested without standing up Qdrant.
  # `query` places the window of a hit cut to fit the reply (`fit_hits/2`).
  def render_search(result, names, query \\ nil)

  def render_search({:ok, results}, names, query) do
    results = results |> fit_hits(names, query) |> fit_rows(&search_payload(&1, names))

    text =
      if results == [] do
        "No results found."
      else
        results
        |> Enum.with_index(1)
        |> Enum.map_join("\n", fn {r, i} -> format_search_result(r, i, names) end)
      end

    {:ok, text, %{"results" => Enum.map(results, &search_payload(&1, names))}}
  end

  # A spent budget is a PLAN limit, not an outage. Naming the key lets a client
  # tell "upgrade" from "try again later", and matches the `limit_key` the REST
  # 402 carries for the same refusal.
  def render_search({:error, :search_cap_exceeded, limit}, _names, _query),
    do: search_cap_error(limit)

  def render_search({:error, :search_busy}, _names, _query), do: search_busy_error()

  # kwsearch down with no sparse store to fall back to (`KeywordStore`).
  def render_search({:error, :keyword_degraded}, _names, _query),
    do: {:error, Search.keyword_unavailable_message()}

  # Was `{:ok, "Search unavailable."}` — an outage reported as success, which
  # no client could distinguish from a genuine zero-hit search, and which a
  # retry loop would never retry.
  def render_search({:error, reason}, _names, _query) do
    if Crypto.transient_dek_error?(reason),
      do: {:error, key_unavailable(reason)},
      else: {:error, Search.input_error_message(reason) || "Search unavailable."}
  end

  # A listing's or a search's rows, counted as sent: escapes, titles, paths,
  # tags. In bytes, so text that costs a token per character (Chinese) also
  # stays under the client's token cutoff.
  @rows_bytes 45_000

  # Whole chunks can pass the reply cap. Then each long one is cut to a window
  # around its match, the largest with which every hit fits.
  defp fit_hits(results, names, query) do
    Enum.reduce_while([1_500, 750, 300, 100], results, fn chars, rows ->
      if Enum.sum_by(rows, &payload_bytes(search_payload(&1, names))) <= @rows_bytes,
        do: {:halt, rows},
        else:
          {:cont, Enum.map(results, &%{&1 | text: Search.window(&1.text || "", query, chars)})}
    end)
  end

  # Only rows with kilobytes of path and tags each reach this: the last go.
  defp fit_rows(rows, payload) do
    {kept, _rest} = Page.take(rows, 0, &payload_bytes(payload.(&1)), @rows_bytes)
    kept
  end

  defp payload_bytes(payload), do: byte_size(Engram.Json.encode!(payload)) + 1

  # `:recent` when query is blank AND similar_to is absent. `similar_to` and a
  # non-blank query never combine: naming a source note AND asking a question
  # is an ambiguous request, not a widened one. A blank query plus a ranking
  # filter is a fixable error, not a silently-ignored one: the recent listing
  # is unfiltered, so honoring the call would silently return the wrong answer
  # to a filtered ask.
  defp search_kind(args) do
    similar = args["similar_to"]
    blank? = String.trim(args["query"] || "") == ""

    cond do
      is_binary(similar) and not blank? ->
        {:error, "Pass query or similar_to, not both"}

      is_binary(similar) and String.trim(similar) == "" ->
        {:error, "similar_to must be a note path"}

      is_binary(similar) ->
        {:ok, :similar}

      # A param that does not parse is an error here, not dropped: dropping
      # the only filter would list every recent note as if it were filtered.
      blank? ->
        case Search.filter_opts(args) do
          {_, [_ | _] = bad} ->
            {:error, "Invalid #{Enum.join(bad, ", ")}"}

          {filters, []} ->
            if Search.NoteFilter.any?(filters), do: {:ok, :filter}, else: {:ok, :recent}
        end

      true ->
        {:ok, :query}
    end
  end

  # The source must be unambiguous: the same path can exist in several vaults.
  # `get_note_metadata/3`, not `get_note/3` — this never reads title/content/
  # tags, so decrypting them would be pure overhead (and a needless crash
  # surface on corrupt ciphertext). Resolution still goes through the same
  # `user_id AND vault_id` scoped query `get_note/3` uses (Notes.scoped/2),
  # not just RLS, so a path that exists only in another user's vault, or only
  # in a vault outside the `vaults` list this credential was given, resolves
  # to :not_found here — never a cross-tenant hit.
  defp similar_source(user, vaults, path) do
    hits = for v <- vaults, {:ok, note} <- [Notes.get_note_metadata(user, v, path)], do: {note, v}

    case hits do
      [{note, _v}] ->
        {:ok, note}

      [] ->
        ToolError.error(:note_not_found, "Note not found: #{path}")

      many ->
        names = Enum.map_join(many, ", ", fn {_n, v} -> v.name end)
        {:error, "#{path} exists in #{length(many)} vaults (#{names}); pass vault_id to pick one"}
    end
  end

  # `dense_indexed_hash` is nil unless the last index pass wrote dense vectors
  # (EmbedNote.stamp_embed_hash/3). Qdrant rejects a recommend whose positive
  # point has no dense vector, so refuse here with a message the caller can act on.
  # A dense-stamped note still has sparse-only points (frontmatter, data) or
  # none at all (canvas, base), so only its dense points are positives.
  defp stored_points(%{dense_indexed_hash: nil}, path), do: {:error, not_embedded(path)}

  defp stored_points(note, path) do
    case Engram.Indexing.dense_point_ids_for_note(note) do
      {:ok, []} -> {:error, not_embedded(path)}
      {:ok, ids} -> {:ok, ids}
      {:error, _} = err -> render_search(err, %{})
    end
  end

  defp not_embedded(path),
    do:
      "#{path} has no stored embedding yet (it may be new, empty, or not embedded on " <>
        "your plan); try again later, or use query instead"

  # Renders a `Search.similar/4` result for the `similar_to` tool path.
  #
  # A Qdrant 400/404 on `recommend` means the positive point ids it was given
  # no longer resolve to a stored dense vector (stale/deleted points — the
  # `dense_indexed_hash` pre-check in `stored_points/2` catches the note-level
  # case, this catches the point-level one). That is the same fixable
  # situation `not_embedded/1` already names, not a generic outage.
  #
  # On success, drop any hit that is the source note itself: `must_not:
  # has_id` in `Qdrant.recommend_body/2` excludes the positive points by id,
  # but a stale point a failed `delete_points_for_note`/reindex left behind
  # can still belong to the source note and surface under its
  # {vault_id, source_path} after grouping. Filtered here, after grouping,
  # because that's where source_path/vault_id are finally decrypted.
  defp render_similar({:error, {status, _body}}, _names, _note, path) when status in [400, 404],
    do: {:error, not_embedded(path)}

  defp render_similar({:ok, results}, names, note, path) do
    render_search({:ok, Enum.reject(results, &source_result?(&1, note, path))}, names)
  end

  defp render_similar(other, names, _note, _path), do: render_search(other, names)

  defp source_result?(result, note, path),
    do: result[:source_path] == path and to_string(result[:vault_id]) == to_string(note.vault_id)

  # Same result shape as render_search/2; vault labels only in cross-vault mode.
  # Filters with no query (#2083): answered in Postgres, newest first, no
  # embed and no search budget. Each vault gives its newest `limit`, merged.
  defp filtered(user, vaults, args, names) do
    limit = max(1, min(args["limit"] || 5, 20))
    filter = build_search_opts(args)

    case Search.filter_page(user, vaults, filter, limit: limit) do
      {:ok, pages} ->
        pages
        |> Enum.flat_map(fn {v, %{notes: notes}} -> Enum.map(notes, &{&1, v}) end)
        |> Enum.sort_by(fn {n, _v} -> n.updated_at end, {:desc, DateTime})
        |> Enum.take(limit)
        |> render_recent(names, "No notes match these filters.")

      err ->
        render_search(err, names)
    end
  end

  defp render_recent(pairs, names, empty_text \\ "No notes yet.") do
    pairs = fit_rows(pairs, &recent_payload(&1, names))

    text =
      if pairs == [] do
        empty_text
      else
        Enum.join(
          [
            "Recently updated:"
            | Enum.map(pairs, fn {n, _v} -> "- #{n.path} (#{n.updated_at})" end)
          ],
          "\n"
        )
      end

    {:ok, text, %{"results" => Enum.map(pairs, &recent_payload(&1, names))}}
  end

  defp recent_payload({n, v}, names) do
    payload = %{
      "score" => 0,
      "title" => n.title,
      "source_path" => n.path,
      "tags" => n.tags || [],
      "text" => ""
    }

    if names == %{},
      do: payload,
      else:
        Map.merge(payload, %{"vault_id" => to_string(v.id), "vault" => names[to_string(v.id)]})
  end

  # Mirrors `format_search_result/3` field for field, so a client reading
  # structuredContent sees exactly what the markdown shows. `vault_id`/`vault`
  # are present only in cross-vault mode, matching the rendered label.
  defp search_payload(r, names) do
    %{
      "score" => r.score,
      "title" => r[:title],
      "heading_path" => r[:heading_path],
      "source_path" => r[:source_path],
      "tags" => r[:tags] || [],
      "text" => r.text
    }
    |> maybe_vault(r, names)
  end

  defp maybe_vault(payload, _r, names) when names == %{}, do: payload

  defp maybe_vault(payload, r, names) do
    id = r[:vault_id] && to_string(r.vault_id)

    Map.merge(payload, %{"vault_id" => id, "vault" => id && names[id]})
  end

  # The attachments and subfolders of this page. A cursor that is not one of
  # theirs is a note cursor: they were all listed before it.
  defp folder_extras(user, vault, folder, recursive?, args, scope) do
    with {:ok, after_key} <- Pager.decode(scope, args["cursor"]),
         {:ok, extras, resume} <- extras_after(user, vault, folder, recursive?, after_key) do
      {page, cut} = Page.take(extras, 0, &extra_bytes/1)
      next = if cut, do: page |> List.last() |> elem(0), else: resume
      {:ok, page, next && Pager.encode(scope, next)}
    else
      {:error, :invalid_cursor} -> {:ok, [], :notes}
      error -> error
    end
  end

  # `[{cursor key, entry}]` past `after_key`, and the key to go on after when
  # these are not all. The subfolders are read once the attachments are through.
  defp extras_after(user, vault, folder, recursive?, {:folder, hash}) do
    with {:ok, folders} <- paged_subfolders(user, vault, folder, recursive?),
         do: {:ok, Enum.drop_while(folders, fn {{:folder, key}, _} -> key <= hash end), nil}
  end

  defp extras_after(user, vault, folder, recursive?, after_key) do
    after_id = with {:attachment, id} <- after_key, do: id

    with {:ok, atts, resume} <-
           Engram.Attachments.list_in_folder_page(
             user,
             vault,
             folder,
             after_id,
             Engram.Batch.page_default()
           ) do
      atts = Enum.map(atts, &{{:attachment, &1.id}, &1})

      cond do
        resume && atts == [] ->
          extras_after(user, vault, folder, recursive?, {:attachment, resume})

        resume ->
          {:ok, atts, {:attachment, resume}}

        true ->
          with {:ok, folders, nil} <- extras_after(user, vault, folder, recursive?, {:folder, ""}),
               do: {:ok, atts ++ folders, nil}
      end
    end
  end

  # The notes that fit beside `extras`: none while extras remain.
  defp folder_notes(_user, _vault, _folder, _args, _extras, next) when is_binary(next),
    do: {:ok, [], next}

  defp folder_notes(user, vault, folder, args, extras, next) do
    room = Page.max_bytes() - Enum.sum_by(extras, &extra_bytes/1)

    fit = fn notes ->
      notes |> Page.take(0, &Page.row_bytes(note_row(&1)), room) |> elem(0) |> length()
    end

    args = if next == :notes, do: args, else: Map.delete(args, "cursor")

    with {:ok, %{notes: notes, next_cursor: next}} <-
           Notes.list_notes_in_folder_page(user, vault, folder, [{:fit, fit} | Pager.opts(args)]),
         do: {:ok, notes, next}
  end

  defp extra_bytes({{:attachment, _}, a}), do: Page.row_bytes(attachment_row(a))
  defp extra_bytes({{:folder, _}, f}), do: Page.row_bytes(f)

  defp note_row(n), do: %{"title" => n.title, "path" => n.path, "tags" => n.tags || []}
  defp attachment_row(a), do: %{"name" => Path.basename(a.path), "path" => a.path}

  @doc false
  # Render list_folder output. Public (doc: false) so both branches — including
  # the failure one, which no fixture can force through Notes — are directly
  # testable, the same reason `render_search/2` is public.
  def render_folder({:ok, notes, atts, folders}, folder),
    do: render_folder({:ok, notes, atts, folders, nil}, folder)

  def render_folder({:ok, notes, atts, folders, next_cursor}, folder) do
    label = folder_label(folder)

    text =
      if notes == [] and atts == [] and folders == [] do
        "No notes found in folder: #{label}"
      else
        entry_rows =
          if notes == [] and atts == [] do
            []
          else
            note_rows =
              Enum.map(notes, fn n ->
                tags = if n.tags && n.tags != [], do: Enum.join(n.tags, ", "), else: ""
                "| #{n.title} | #{n.path} | #{tags} |"
              end)

            att_rows =
              Enum.map(atts, fn a ->
                "| #{Path.basename(a.path)} | #{a.path} | (attachment) |"
              end)

            ["", "| Title | Path | Tags |", "|-------|------|------|"] ++ note_rows ++ att_rows
          end

        folder_rows =
          if folders == [] do
            []
          else
            rows = Enum.map(folders, fn f -> "| #{f["folder"]} | #{f["count"]} |" end)
            ["", "**Subfolders:**", "", "| Folder | Notes |", "|--------|-------|"] ++ rows
          end

        more_rows =
          if next_cursor,
            do: [
              "",
              "More entries remain (truncated). Call list_folder again with cursor: " <>
                "#{next_cursor} until next_cursor is null."
            ],
            else: []

        Enum.join(["**Folder:** #{label}"] ++ entry_rows ++ folder_rows ++ more_rows, "\n")
      end

    structured = %{
      # Raw path, not the "(root)" label — this is what a client echoes back.
      "folder" => folder,
      "notes" => Enum.map(notes, &note_row/1),
      "attachments" => Enum.map(atts, &attachment_row/1),
      "folders" => folders,
      "next_cursor" => next_cursor,
      "truncated" => next_cursor != nil
    }

    {:ok, text, structured}
  end

  # Was `{:ok, "Could not list folder ...#{inspect(reason)}"}` — a storage
  # failure reported as success, so no client could tell it from an empty
  # folder, and the reason was `inspect/1`ed into the response body. The
  # reason is logged, not returned: it originates deep in Notes/Attachments
  # and can carry decrypted struct fields.
  def render_folder({:error, reason}, folder) do
    require Logger

    Logger.error(
      "mcp list_folder failed",
      Engram.Logger.Metadata.with_category(:error, :http,
        reason_label: Engram.Telemetry.error_kind(reason)
      )
    )

    {:error, "Could not list folder: #{folder_label(folder)}"}
  end

  defp folder_label(folder) when folder in ["", nil], do: "(root)"
  defp folder_label(folder), do: folder

  # `VaultIndex` adds the index and the steps.
  defp folder_overview(user, vault, folder) do
    folder = folder |> Notes.PathSanitizer.sanitize() |> String.trim("/")

    case folders_in(user, vault, folder) do
      {:ok, folders} when folder == "" or is_map_key(folders, folder) ->
        indexed = VaultIndex.folders(user, vault)
        text = FolderOverview.text(user, vault, folder, folders, indexed)
        {:ok, text, %{"folder" => folder, "overview" => text}}

      {:ok, _folders} ->
        ToolError.error(
          :invalid_arguments,
          "No folder #{folder}. list_folder shows what is there."
        )

      error ->
        render_folder(error, folder)
    end
  end

  # Every folder of the vault, `%{path => notes directly inside}`: the folders
  # that hold a note (or were created on purpose), those that hold an
  # attachment, and every ancestor of either. `list_folder` of a folder reads
  # by `Folders.Children`, which must agree (`Folders.ChildrenTest`). A folder
  # without notes of its own counts 0, which is what listing its notes returns.
  # The root ("") is here only when it holds notes.
  defp all_folders(user, vault) do
    with {:ok, counted} <- Notes.list_folders_with_counts(user, vault),
         {:ok, attachment_folders} <- Engram.Attachments.list_folders(user, vault) do
      counts = Map.new(counted, &{&1.folder || "", &1.count})
      paths = Map.keys(counts) ++ attachment_folders

      {:ok, Enum.reduce(paths, counts, &Rows.put_with_ancestors(&2, &1))}
    end
  end

  # `subfolders/4` as `[{cursor key, row}]` in cursor order. A listing too long
  # for one reply is kept until the vault's next write, so its later pages do
  # not read the folder again. One per vault, the last one read
  # (`VaultScanCache`). The seq is read before the rows: they are never older.
  # The whole vault is not kept twice: `all_folders/2` caches its own reads.
  defp paged_subfolders(user, vault, folder, recursive?) do
    seq = Repo.with_tenant!(user.id, fn -> Vaults.raw_current_seq(vault.id) end)

    case VaultScanCache.get(vault.id, seq, :long_listing) do
      {:ok, {^folder, ^recursive?, folders}} ->
        {:ok, folders}

      _ ->
        with {:ok, rows} <- subfolders(user, vault, folder, recursive?) do
          folders =
            rows
            |> Enum.map(&{{:folder, NotesPage.hash(&1["folder"])}, &1})
            |> Enum.sort_by(&elem(&1, 0))

          {_page, cut} = Page.take(folders, 0, &extra_bytes/1)

          if cut && not (recursive? and folder == ""),
            do: VaultScanCache.put(vault.id, seq, :long_listing, {folder, recursive?, folders})

          {:ok, folders}
        end
    end
  end

  # The subfolders `list_folder` shows: the direct ones, or every one below
  # (`recursive?`). Read from the folder down (`Folders.Children`), except on a
  # self-host whose folder upgrade has not run (`Rows.explicit_reads?/0`).
  defp subfolders(user, vault, folder, recursive?) do
    if recursive? or not Rows.explicit_reads?() do
      with {:ok, all} <- folders_in(user, vault, folder),
           do: {:ok, under(all, folder, recursive?)}
    else
      with {:ok, counts} <- Children.counts(user, vault, folder), do: {:ok, folder_rows(counts)}
    end
  end

  # `all_folders/2` for `folder` and below: only its subtree is read. The root
  # is the whole vault.
  defp folders_in(user, vault, folder) do
    if folder != "" and Rows.explicit_reads?(),
      do: Children.tree(user, vault, folder),
      else: all_folders(user, vault)
  end

  defp under(all_folders, folder, recursive?) do
    prefix = if folder == "", do: "", else: folder <> "/"

    folder_rows(
      for {path, _count} = row <- all_folders,
          path != "" and path != folder and String.starts_with?(path, prefix),
          recursive? or not String.contains?(String.replace_prefix(path, prefix, ""), "/"),
          do: row
    )
  end

  defp folder_rows(counts),
    do: for({path, count} <- counts, do: %{"folder" => path, "count" => count})

  defp format_search_result(r, i, names) do
    ["## Result #{i} (score: #{Float.round(r.score, 3)})"]
    |> maybe_line(vault_label(r, names))
    |> maybe_line(r[:title] && "**Title:** #{r.title}")
    |> maybe_line(r[:heading_path] && "**Section:** #{r.heading_path}")
    |> maybe_line(r[:source_path] && "**Source:** #{r.source_path}")
    |> maybe_line(r[:tags] && r.tags != [] && "**Tags:** #{Enum.join(r.tags, ", ")}")
    |> Kernel.++(["\n#{r.text}\n"])
    |> Enum.join("\n")
  end

  defp maybe_line(lines, line) when is_binary(line), do: lines ++ [line]
  defp maybe_line(lines, _falsy), do: lines

  defp vault_label(_r, names) when map_size(names) == 0, do: nil

  defp vault_label(r, names) do
    case names[to_string(r[:vault_id])] do
      name when is_binary(name) -> "**Vault:** #{name} (#{r[:vault_id]})"
      _ -> nil
    end
  end

  defp do_replace(content, find, replace, -1),
    do: {String.replace(content, find, replace), count_matches(content, find, 0, 0)}

  defp do_replace(content, find, replace, occurrence) do
    parts = String.split(content, find)

    if occurrence >= length(parts) - 1 do
      {content, 0}
    else
      before = Enum.take(parts, occurrence + 1) |> Enum.join(find)
      after_parts = Enum.drop(parts, occurrence + 1) |> Enum.join(find)
      {before <> replace <> after_parts, 1}
    end
  end

  # The one `Notes.upsert_note` result ladder for this module. Two of its
  # clauses are load-bearing and were easy to omit when every write site spelled
  # the ladder out for itself:
  #
  #   * `{:error, :version_conflict, note}` is a 3-TUPLE. `{:error, reason}`
  #     does not match it, so without its own clause a contended write raises
  #     CaseClauseError instead of reporting. #1335 made it reachable for
  #     callers that declare no base_hash, which is all of MCP.
  #   * `:note_deleted` is a distinct outcome, not a generic failure. Callers
  #     that name a `:deleted` message report it as one; the rest fold it into
  #     `:error`, exactly as their own ladders did.
  #   * a binary reason is a message a `rmw_upsert` rebuild function already
  #     built for the caller (e.g. a content-shape guard), so it is passed
  #     through verbatim rather than replaced with the generic `msgs[:error]`.
  #     `Notes.upsert_note/4`'s own error reasons are never binaries (its spec
  #     is Ecto.Changeset.t() | atom() | {atom(), ...}), so this can't shadow
  #     an internal failure detail leaking to the caller.
  @doc """
  The line every successful MCP write reply ends with (#2294). Search lags a
  write by the agent settle (`EmbedNote.agent_settle_seconds/0`) plus the
  embed itself; agents that searched straight away reported their notes as
  missing.
  """
  @spec index_delay_hint(non_neg_integer()) :: String.t()
  def index_delay_hint(seconds \\ EmbedNote.agent_settle_seconds()) do
    "search_notes sees this change once indexing starts, at least #{seconds}s from now; " <>
      "use read_notes to read it until then."
  end

  # The hint in both halves of a success: the text for clients that render it,
  # and `Tools` `@index_delay_properties` for clients that read only
  # `structuredContent`. Every tool that queues an embed replies through here.
  defp with_index_delay({:ok, text, structured}, seconds) do
    {:ok, text <> "\n" <> index_delay_hint(seconds),
     Map.merge(structured, %{
       "search_indexing_starts_in_seconds" => seconds,
       "search_note" => index_delay_hint(seconds)
     })}
  end

  # Every failure here used to come back as `{:ok, apologetic_sentence}` — a
  # write that did not happen, reported as one that did. A model reading only
  # `isError` had no way to tell a landed write from a version conflict, so it
  # moved on instead of retrying. #1660 flips them; `structured` rides along on
  # the success branch to satisfy the outputSchema promise.
  defp upsert_reply(result, msgs, structured) do
    case result do
      {:ok, _note} ->
        with_index_delay({:ok, msgs[:ok], structured}, EmbedNote.agent_settle_seconds())

      {:error, :version_conflict, _note} ->
        ToolError.error(:version_conflict, msgs[:conflict])

      {:error, :note_deleted} ->
        ToolError.error(:note_not_found, msgs[:deleted] || msgs[:error])

      {:error, :too_large} ->
        ToolError.error(:note_too_large, @too_large)

      {:error, {:invalid_canvas, rule}} ->
        ToolError.error(:invalid_canvas, "Not a valid .canvas: #{rule}")

      {:error, :invalid_path} ->
        ToolError.error(:invalid_path, Notes.PathSanitizer.invalid_path_message())

      {:error, :crdt_state_drift} ->
        ToolError.error(
          :note_state_drift,
          "This note's stored sync state is inconsistent, so it cannot be written " <>
            "until it is repaired. Retrying will not help."
        )

      {:error, {:notes_cap_reached, limit, _count}} ->
        ToolError.error(
          :notes_cap_exceeded,
          "notes_cap: your plan's limit of #{limit} notes is reached. Delete notes " <>
            "to add more."
        )

      {:error, {:folders_cap_reached, limit, _count}} ->
        ToolError.error(
          :folders_cap_exceeded,
          "folders_cap: this vault is at your plan's limit of #{limit} folders. Use a " <>
            "folder it already has, or delete one first."
        )

      {:error, %Ecto.Changeset{errors: errors}} when is_list(errors) ->
        if Keyword.has_key?(errors, :path),
          do: ToolError.error(:invalid_path, "path is empty or invalid"),
          else: {:error, msgs[:error]}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, {code, message}} = coded when is_atom(code) and is_binary(message) ->
        coded

      {:error, _reason} ->
        {:error, msgs[:error]}
    end
  end

  @doc false
  # The one MCP refusal for a spent daily budget: search_notes and
  # suggest_folder (`ai_searches_per_day`) and the controller's tools/call gate
  # (`interactions_per_day`). The copy (cap, reset, what still works)
  # is `Engram.DailyBudget.message/2`, the one owner of daily-budget
  # wording; the meter's key rides in `_meta` (`ToolError.limit_refusal/2`).
  @spec budget_refusal(Engram.DailyBudget.meter(), integer()) ::
          {:error, {:rate_limited, String.t(), ToolError.meta()}}
  def budget_refusal(meter, cap),
    do: ToolError.limit_refusal(meter, Engram.DailyBudget.message(meter, cap))

  defp search_cap_error(cap), do: budget_refusal(:ai_searches_per_day, cap)

  # Too many of this user's searches (or this node's) in flight at once
  # (`Engram.Search.Gate`). Retryable in seconds, unlike the daily cap.
  defp search_busy_error,
    do:
      ToolError.error(
        :rate_limited,
        "Too many searches at once; run fewer in parallel and retry in a few seconds"
      )

  # "end" stays byte-identical to the pre-position append (existing tests
  # pin the old behavior). "start" inserts right after the frontmatter
  # fence when present, so frontmatter bytes are never touched; with no
  # frontmatter (or an empty note) it goes to the very top.
  defp place_text(content, text, "end"), do: String.trim_trailing(content, "\n") <> "\n" <> text

  defp place_text(content, text, "start") do
    case Frontmatter.split(content) do
      {nil, body} ->
        text <> "\n" <> body

      {_frontmatter, body} ->
        # `content` minus the `body` suffix is everything up to and including
        # the closing fence. When the note is ONLY frontmatter with no
        # trailing newline, `body` is "" and that prefix is `content`
        # unchanged (ends in "---", not "\n") — gluing `text` straight onto
        # the fence instead of starting a new line after it, exactly the
        # shape Frontmatter.project/4 always guarantees on write
        # (`"---\n" <> block <> "---\n" <> body`, frontmatter.ex ~418).
        prefix = String.replace_suffix(content, body, "")
        prefix = if String.ends_with?(prefix, "\n"), do: prefix, else: prefix <> "\n"
        prefix <> text <> "\n" <> body
    end
  end

  # nil (missing key, or an explicit JSON null from a strict-schema client) is
  # the only thing that defaults to "end". Everything else, including the
  # boolean false, must be exactly "end" or "start" or it is a fixable error
  # rather than a silent default.
  defp resolve_append_position(nil), do: {:ok, "end"}
  defp resolve_append_position(position) when position in ["end", "start"], do: {:ok, position}
  defp resolve_append_position(_), do: {:error, "position must be end or start"}

  # position "end" never changes the note's shape, so it needs no guard.
  #
  # position "start" prepends `text` in front of the current body (after any
  # frontmatter fence). The resulting body (`text <> "\n" <> body`) is what
  # CrdtBridge.ingest_plaintext/2 re-splits into frontmatter/body on the next
  # write, and what CrdtBridge.normalize_doc/1 re-splits on the next CRDT room
  # bind. If that combined body itself parses as starting with real
  # frontmatter (e.g. caller text opens with "---" and later text closes it
  # into a YAML map), the accidental block gets silently lifted into the
  # note's real frontmatter, regardless of whether the note had frontmatter
  # before this write, since the body is checked independently of any
  # existing frontmatter prefix. Refuse rather than write something that only
  # misparses later.
  defp guard_start_frontmatter_safety("end", _current, _text), do: :ok

  defp guard_start_frontmatter_safety("start", current, text) do
    {_frontmatter, body} = Frontmatter.split(current)

    case Frontmatter.split(text <> "\n" <> body) do
      {nil, _} ->
        :ok

      {_frontmatter, _body} ->
        {:error,
         "text would be read as frontmatter at the top of this note; start it with " <>
           "something other than a --- line, or use position end"}
    end
  end

  # A reason from deep in Notes/Folders/Attachments can carry decrypted struct
  # fields, so it is logged with a low-cardinality label and never rendered
  # into the response. Replaces four `inspect(reason)`-into-the-body sites.
  # Every delete tool's result: the payload plus the undo handle (#609). An
  # absent delete removed nothing, so it has nothing to undo.
  defp deleted_result(user, text, payload, restorable?, op) do
    if restorable? do
      until = Engram.Folders.restorable_until(user)

      {:ok,
       text <>
         "\nMoved to trash until #{Date.to_iso8601(DateTime.to_date(until))}: " <>
         "call restore_deleted with op_id #{op} to undo.",
       Map.merge(payload, %{
         "delete_op_id" => op,
         "restorable_until" => DateTime.to_iso8601(until)
       })}
    else
      {:ok, text, Map.merge(payload, %{"delete_op_id" => nil, "restorable_until" => nil})}
    end
  end

  defp wire_skip(skip) do
    skip
    |> Map.new(fn {k, v} ->
      {Atom.to_string(k), if(is_atom(v), do: Atom.to_string(v), else: v)}
    end)
  end

  defp skip_label(%{"path" => path, "reason" => reason}), do: "#{path} (#{reason})"
  defp skip_label(%{"kind" => kind, "reason" => reason}), do: "a #{kind} (#{reason})"

  # Restore commits chunk by chunk outside the request transaction, so a raise
  # midway keeps the chunks before it (#609). Turn it into an answer the agent
  # can act on (retry) instead of the controller's generic trapped error. The
  # raise is logged with its kind, never inspected into the reply.
  defp restore_op(user, vault, op_id) do
    Engram.Folders.restore_op(user, vault, op_id)
  rescue
    e -> {:error, e}
  end

  # A path outside the vault keeps `rename_note/4`'s own refusal.
  defp rename_keeping_kind(user, vault, from, to) do
    case Notes.PathSanitizer.validate(to) do
      {:ok, _} ->
        if Notes.PathSanitizer.keeps_extension?(from, to),
          do: Notes.rename_note(user, vault, from, to),
          else: {:error, :extension}

      error ->
        error
    end
  end

  defp log_and_error(op, reason, message) do
    log_failure(:error, op, reason)
    {:error, message}
  end

  defp log_failure(level, op, reason) do
    require Logger

    Logger.log(
      level,
      "mcp #{op} failed",
      Engram.Logger.Metadata.with_category(level, :http,
        tool: op,
        reason_label: Engram.Telemetry.error_kind(reason),
        http_status: http_status(reason)
      )
    )
  end

  # The status of an upstream HTTP error, never its body (bounded, safe).
  defp http_status({status, _body}) when is_integer(status), do: status
  defp http_status(_reason), do: nil

  # Search hits → `{folder, count}` sorted by descending count. Shared by
  # suggest_folder (which takes the top N) and auto_place_folder (the head).
  defp folder_counts(results) do
    results
    |> Enum.map(&Engram.Notes.Helpers.extract_folder(&1[:source_path] || ""))
    |> Enum.frequencies()
    |> Enum.sort_by(fn {_f, c} -> -c end)
  end

  @doc """
  The part of a tool call that does external I/O, run BEFORE the request
  transaction opens (`EngramWeb.McpController`) so no pooled connection is
  held across it. `create_note`'s auto-placement is a Voyage embed plus a
  Qdrant query; its answer rides in `args` under the atom key
  `:placed_folder`, which JSON arguments can never carry.
  """
  @spec before_txn(String.t(), map(), term(), map()) :: map()
  def before_txn("create_note", user, vault, args) do
    if explicit_folder(args),
      do: args,
      else:
        Map.put(
          args,
          :placed_folder,
          auto_place_folder(user, vault, title(args), args["content"] || "")
        )
  end

  # Section edits: the CommonMark parse (ParseGate, up to seconds) runs here,
  # before the request transaction opens, on the note as it is now. Inside the
  # transaction rmw_note/5 reuses the result when the text is unchanged, so the
  # parse holds no pool connection and, on a lost race, no vault lock.
  def before_txn(tool, user, vault, args) when tool in ["update_section", "edit_note"] do
    with {:ok, rebuild} <- section_rebuild(tool, args),
         {:ok, prepared} <- Notes.rmw_prepare(user, vault, args["path"] || "", rebuild) do
      Map.put(args, :rmw_prepared, prepared)
    else
      _ -> args
    end
  end

  def before_txn(_tool, _user, _vault, args), do: args

  # The same rebuild the handler builds from the same args; :none for any
  # input the handler refuses before rebuilding.
  defp section_rebuild("update_section", args),
    do: replace_rebuild(args["heading"] || "", args["content"] || "", args["level"] || 2)

  defp section_rebuild("edit_note", %{"mode" => "replace_section"} = args),
    do: replace_rebuild(args["heading"], args["content"], args["level"] || 2)

  defp section_rebuild("edit_note", %{"mode" => "insert_section"} = args) do
    level = args["level"] || 2

    with true <- is_binary(args["heading"]) and is_binary(args["content"]),
         true <- is_integer(level) and level in 1..6,
         {:ok, position} <- resolve_insert_position(args["position"]) do
      {:ok, inserted_section({args["heading"], level, position, args["content"]})}
    else
      _ -> :none
    end
  end

  defp section_rebuild(_tool, _args), do: :none

  defp replace_rebuild(heading, content, level)
       when is_binary(heading) and is_binary(content) and is_integer(level) and level in 1..6,
       do: {:ok, fn current -> replaced_section(current, heading, content, level) end}

  defp replace_rebuild(_heading, _content, _level), do: :none

  defp title(args), do: args["title"] || "Untitled"

  # A leading `/` on an MCP note path is the vault root, as every MCP read
  # already treats it (`get_notes` sanitizes). An MCP path is never an
  # Obsidian file path, so it cannot name a file outside the vault; what is
  # left after the strip still goes through `PathSanitizer.validate/1`.
  defp mcp_path(nil), do: ""
  defp mcp_path(path) when is_binary(path), do: String.trim_leading(path, "/")
  defp mcp_path(path), do: path

  # `PathSanitizer.validate/1` as an MCP refusal, for the one tool that
  # sanitizes a note path itself before writing.
  defp note_path(path) do
    with {:error, :invalid_path} <- Notes.PathSanitizer.validate(path),
         do: ToolError.error(:invalid_path, Notes.PathSanitizer.invalid_path_message())
  end

  defp explicit_folder(%{"suggested_folder" => f}) when is_binary(f) and f != "",
    do: String.trim_trailing(f, "/")

  defp explicit_folder(_args), do: nil

  defp auto_place_folder(user, vault, title, content) do
    query =
      "#{title} #{String.slice(content, 0, 300)}" |> String.replace("\n", " ") |> String.trim()

    if query == "" do
      ""
    else
      # Degrades on an empty budget instead of failing the write. This search
      # IS charged — it costs a Voyage embed and a Qdrant query like any other,
      # and leaving it free made the write path an unmetered search channel.
      # But auto-placement is incidental to creating a note, so a spent budget
      # drops the note in the default folder rather than refusing the create.
      # `internal: true`: no client asked for this search (the metric's
      # `surface` label); analytics keeps the MCP surface.
      case Search.search(user, vault, query,
             limit: 10,
             diversity: 0,
             surface: "mcp",
             internal: true
           ) do
        {:ok, results} when results != [] ->
          case folder_counts(results) do
            [{folder, _} | _] -> folder
            _ -> ""
          end

        # A failed search (Qdrant down or timed out) must not fail the create
        # either, but it is logged: the default folder is a plausible answer,
        # so without the line this would be the one silent search failure.
        # Busy and a spent budget are already counted where they happen.
        {:error, reason} when reason != :search_busy ->
          log_failure(:warning, "auto_place_folder", reason)
          ""

        # A spent budget drops the note in the default folder instead of
        # failing the create (auto-placement is incidental to a write), and
        # the reply says why. The search IS charged otherwise: it costs a
        # Voyage embed and a vector query like any other, and leaving it
        # uncharged made the write path an unmetered search channel.
        {:error, :search_cap_exceeded, _cap} ->
          :budget_spent

        _ ->
          ""
      end
    end
  end

  defp now, do: :os.system_time(:second) |> Kernel./(1) |> Float.round(1)

  @doc """
  Render a note for the `get_note` MCP response.

  The note body is returned verbatim (read-modify-write callers depend on it).
  Title/Tags are only injected as a convenience header when the body does not
  already carry them — a note's own frontmatter or leading `# H1` is the
  canonical source, so we don't repeat it (#731). The title is a `**Title:**`
  line, never a `#` heading: a heading reads as part of the note, and a client
  that copies the reply into write_note would save it (#3405). Path/Folder are filesystem
  metadata that never live in the body, so they are always included.
  """
  def format_get_note(note), do: note |> get_note_iodata() |> IO.iodata_to_binary()

  # `piece` is what the text block carries for the content: the content
  # itself, or its escaped piece on the wire (`render_note/4`).
  defp get_note_iodata(note, piece \\ nil) do
    content = note.content || ""

    # One parse for both halves. `Frontmatter.split/1` returns {block | nil,
    # body} and already handles the edge cases the regexes here used to miss
    # (closing fence at EOF, CRLF, empty block). Stripping a leading BOM is the
    # only thing this call site adds over it.
    {fm, body} = content |> String.replace_prefix("﻿", "") |> Frontmatter.split()

    # Suppress an injected field only when the body actually carries it: a
    # frontmatter `title:`/`tags:` key, or (for the title) a body `# H1`.
    body_has_title = fm_has_key?(fm, "title") or body_has_h1?(body)
    inject_tags? = note.tags && note.tags != [] && not fm_has_key?(fm, "tags")

    title_lines = if body_has_title, do: [], else: ["**Title:** #{note.title}"]
    tag_lines = if inject_tags?, do: ["**Tags:** #{Enum.join(note.tags, ", ")}"], else: []

    # iodata: `get_notes` joins every note into its text block in ONE copy
    # (`render_notes/5`), instead of a copy per note and another per join.
    Enum.intersperse(
      title_lines ++
        tag_lines ++
        ["**Path:** #{note.path}", "**Folder:** #{note.folder || ""}"] ++
        hash_lines(note) ++ ["", piece || content],
      "\n"
    )
  end

  # Text-only clients see no structuredContent, so the base_hash for a later
  # write_note rides in the header too.
  defp hash_lines(%{content_hash: hash}) when is_binary(hash), do: ["**Content hash:** #{hash}"]
  defp hash_lines(_note), do: []

  defp fm_has_key?(nil, _key), do: false
  # `[ \t]*`, not `\s*`: `\s` crosses newlines, so a miss backtracked from
  # every line start (28 s on 200 KB of blank frontmatter lines).
  defp fm_has_key?(fm, key), do: Regex.match?(~r/^[ \t]*#{key}[ \t]*:/mi, fm)

  # A level-1 ATX heading at the top of the body (frontmatter already split
  # off by the caller). `##`+ are subheadings, not the title.
  defp body_has_h1?(body), do: Regex.match?(~r/\A#(?!#)\s+/, String.trim_leading(body))

  # The upload URL must name the REST host, which on SaaS is NOT the host this
  # MCP request arrived on: `mcp.engram.page` routes to the MCP endpoint and
  # does not serve REST (see `EngramWeb.Plugs.HostRewrite`). Deriving it from
  # the conn would advertise an endpoint that cannot accept an upload.
  #
  # Self-host sets no rewrite and serves everything canonically, so the
  # endpoint URL is correct there. One code path, every deployment shape.
  # The one statement of how an agent moves attachment bytes itself: over
  # REST, with the MCP connection's own token and the vault header. Shared by
  # the upload and download target tools so the credential contract has one
  # wording.
  defp rest_transfer_preamble(done, verb, vault) do
    """
    Attachments are #{done} over the REST API, not through this tool: the bytes
    never pass through the model. #{verb} the file yourself using the credential
    already authorizing this MCP connection.

    headers (every request below):
      authorization: Bearer <the same token this MCP connection uses>
      x-vault-id: #{vault.id}\
    """
  end

  # `Billing.cap/2` collapses all three "no cap" spellings (`nil`, `:unlimited`,
  # `-1`) to nil before this sees them — rendering `-1` literally used to
  # advertise a negative byte cap, which a model reads as "uploads are
  # disabled". Anything else, including a corrupt negative, stays visible
  # rather than being silently laundered into "unlimited".
  defp render_limit(n) when is_integer(n), do: to_string(n)
  # nil (no cap) or a malformed override — `to_string/1` on a map raises
  # Protocol.UndefinedError, which would take out the whole tool call. This
  # string is advisory: the enforcing gate is
  # `Engram.Attachments.validate_max_file_bytes/2`, which fails CLOSED, so an
  # over-permissive number here cannot let an oversized upload through.
  defp render_limit(_), do: "unlimited"

  # Mirrors what `Vaults.get_vault_by_ref/2` does for every other vault-scoped
  # tool: a UUID matches by id, anything else is slugified and matched against
  # the slug. Done against the already-loaded accessible list rather than by
  # calling that function, so the scope filter stays the only source of truth
  # for what this connection may see.
  # Mirrors `Vaults.get_vault_by_ref/2`'s precedence exactly — UUID, then exact
  # display name, then slug — because `set_vault` resolves against the
  # already-scoped list instead of going through that function, and the two
  # disagreeing is what teaches a model that names are unreliable.
  #
  # Name before slug is load-bearing (#1665): with vaults "Test Vault"
  # (slug `test-vault`) and "Test-Vault" (slug `test-vault-2`), the ref
  # "Test-Vault" slugifies onto the FIRST vault's slug while being the second's
  # exact name. Slug-first would confirm the wrong vault.
  #
  # `slugify_ref/1`, not `slugify/1`: the latter substitutes the literal "vault"
  # for a ref that reduces to nothing, which would match the "vault"-slugged
  # vault for any junk input.
  #
  # Returns every match so the caller can refuse an ambiguous one rather than
  # taking the first. `name` is nil when decryption failed, which matches
  # nothing — correct, since an unreadable name cannot have been referenced.
  defp vaults_matching_ref(accessible, ref) do
    ref = to_string(ref)

    by_slug =
      case Engram.Vaults.slugify_ref(ref) do
        {:ok, slug} -> Enum.filter(accessible, &(&1.slug == slug))
        :error -> []
      end

    cond do
      (ids = Enum.filter(accessible, &(to_string(&1.id) == ref))) != [] -> ids
      (named = Enum.filter(accessible, &(&1.name == ref))) != [] -> named
      true -> by_slug
    end
  end

  # Mirrors the header `format_get_note/1` injects, minus the rendering: the
  # markdown suppresses an injected title/tags when the body already carries
  # them, but the payload always states them — a client reading structured
  # output should not have to parse frontmatter to learn a note's title.
  defp note_payload(note) do
    %{
      "path" => note.path,
      "title" => note.title,
      "folder" => note.folder || "",
      "tags" => note.tags || [],
      "content" => note.content || "",
      "content_hash" => note.content_hash
    }
  end

  # A partial read (section or outline) carries no content_hash. The hash names
  # the WHOLE note; beside part of it, it would let write_note(part, base_hash)
  # pass the guard and replace the note with what the agent composed from part.
  defp partial_read(note), do: %{note | content_hash: nil}

  defp narrow_to_section([{_path, nil}] = fetched, _section, _gate), do: {:ok, fetched}

  defp narrow_to_section([{path, note}], section, gate) do
    case Sections.section(note.content || "", section, gate) do
      {:ok, text} ->
        {:ok, [{path, partial_read(%{note | content: text})}]}

      {:error, {:not_found, hs}} ->
        ToolError.error(:section_not_found, heading_missing_msg(path, section, hs))

      {:error, reason} ->
        {:error, section_error(section, reason)}
    end
  end

  # A note-scoped list, not a network response, so 50/100 are arbitrary but
  # generous caps meant only to stop a huge note from flooding the reply.
  @max_listed_headings 50
  @max_heading_chars 100

  defp heading_missing_msg(path, section, []),
    do: "Heading not found in #{path}: #{section}. This note has no headings."

  defp heading_missing_msg(path, section, hs) do
    total = length(hs)
    listed = hs |> Enum.take(@max_listed_headings) |> Enum.map_join(", ", &truncate_heading/1)

    more =
      if total > @max_listed_headings,
        do: ", and #{total - @max_listed_headings} more",
        else: ""

    "Heading not found in #{path}: #{section}. Headings: #{listed}#{more}"
  end

  defp truncate_heading(%{text: text}) do
    if String.length(text) > @max_heading_chars do
      String.slice(text, 0, @max_heading_chars) <> "..."
    else
      text
    end
  end

  # Note text one get_notes reply may carry; `both` sends the text twice.
  defp page_bytes(args) do
    bytes =
      if args["include_links"] == true, do: Page.max_bytes_with_links(), else: Page.max_bytes()

    if args["format"] == "both", do: div(bytes, 2), else: bytes
  end

  @doc """
  `read_notes` as the MCP controller sends it: `handle/4`'s reply cut down to
  what `format` asks for (each note's text once unless asked), with each note
  body escaped for JSON once (`Engram.JsonStrings.Text`). The text block is a
  `Text`, not a binary, and each `content` a `Jason.Fragment`; with
  `format: "both"` the two share the escaped body and the encoded bytes are
  what `handle/4`'s reply encodes to.
  """
  def read_notes_wire(user, vault, args), do: notes_wire(user, vault, args, "text")

  @doc """
  `get_notes`, the old name: both halves unless `json` is asked for. Clients
  that still call it may hold an outputSchema that obliges the reply to carry
  structuredContent.
  """
  def get_notes_wire(user, vault, %{"format" => "text"} = args),
    do: notes_wire(user, vault, args |> Map.delete("format"), "both")

  def get_notes_wire(user, vault, args), do: notes_wire(user, vault, args, "both")

  defp notes_wire(user, vault, args, default) do
    format = args["format"] || default
    reply = fn -> get_notes(user, vault, Map.put(args, "format", format), :wire) end

    case format do
      "both" -> reply.()
      "text" -> reply_format(reply.(), :text)
      "json" -> reply_format(reply.(), :json)
      _ -> {:error, ~s(format must be "both", "text" or "json")}
    end
  end

  # `text` is the text block alone. Clients differ in which part
  # they give the model: some take structuredContent over the text (Claude
  # Code), some both. With no structuredContent every one of them shows each
  # note once. `json` keeps the payload and shrinks the text block to a stub.
  # Errors pass through.
  defp reply_format({:ok, text, _structured}, :text), do: {:ok, text}

  defp reply_format({:ok, text, %{"notes" => notes} = structured}, :json) do
    stub = "#{length(notes)} note(s) returned in structuredContent."
    {:ok, JsonStrings.Text.new(stub, text.read), structured}
  end

  defp reply_format(other, _format), do: other

  defp get_notes(user, vault, args, mode) do
    paths = args["paths"] || []
    # Some models fill every optional field: an empty section is no section.
    args = if args["section"] == "", do: Map.delete(args, "section"), else: args
    section = args["section"]
    outline? = args["outline"] == true

    # `paths` being a list of strings is already enforced by the dispatch-level
    # schema validator (mcp_controller.ex). The checks left are the ones the
    # schema does NOT declare.
    cond do
      # A script that reads whatever a folder holds asks for nothing when the
      # folder is empty. That is an empty answer, not a failed call.
      paths == [] ->
        read_page(user, vault, [], Map.drop(args, ["section", "cursor"]), mode)

      is_binary(section) and outline? ->
        ToolError.error(:invalid_arguments, "Pass section or outline, not both")

      is_binary(section) and String.trim(section) == "" ->
        ToolError.error(:invalid_arguments, "section must name a heading, e.g. \"Todo\"")

      is_binary(section) and length(paths) > 1 ->
        ToolError.error(
          :invalid_arguments,
          "section reads one note at a time; pass a single path"
        )

      true ->
        read_page(user, vault, paths, args, mode)
    end
  end

  # The most notes one reply reads. A longer `paths` goes on at the cursor, like
  # a reply that ran out of room.
  @notes_per_page 20

  # One reply's worth of the call, from its cursor on. A cursor names a position
  # in `paths`, so its scope holds the arguments it came from.
  defp read_page(user, vault, paths, args, mode) do
    section = args["section"]
    outline? = args["outline"] == true

    call = :erlang.phash2({paths, section, outline?})
    scope = Pager.scope({:get_notes, call}, user, vault)

    case Pager.decode(scope, args["cursor"]) do
      {:error, :invalid_cursor} ->
        ToolError.error(
          :invalid_cursor,
          "unknown cursor: repeat the same call with next_cursor exactly as returned, or " <>
            "leave cursor out to start over"
        )

      {:ok, key} ->
        {index, offset, hash} = key || {0, 0, nil}
        from = %{index: index, offset: offset, hash: hash}

        fetch = fn path ->
          case Notes.get_note(user, vault, path) do
            {:ok, note} -> note
            {:error, :not_found} -> nil
          end
        end

        # One parse deadline for the whole call, across every path.
        gate = ParseGate.call_opts()
        links? = args["include_links"] == true

        # Where outgoing links come from (`link_source/2`): the returned text
        # when it is the whole note, the stored rows when it is a section (its
        # text is part of the note) or an outline (no text kept).
        links = links? && if(outline? or is_binary(section), do: :stored, else: :text)

        {left, rest} = paths |> Enum.drop(from.index) |> Enum.split(@notes_per_page)

        ctx = %{
          user: user,
          vault: vault,
          # Where the next page starts when this one takes all of `left`.
          after_page: if(rest != [], do: {from.index + @notes_per_page, 0, nil}),
          outline?: outline?,
          links: links,
          gate: gate,
          mode: mode,
          scope: scope,
          bytes: page_bytes(args),
          # The text block already holds the YAML, and parsing can be slow.
          properties?: mode == :plain or args["format"] in ["json", "both"]
        }

        if is_binary(section) do
          # Section reads take one path, so fetching it up front is fine.
          whole = fetch.(hd(paths))

          with {:ok, [{path, note}]} <- narrow_to_section([{hd(paths), whole}], section, gate),
               do: render_notes(ctx, [{path, fn -> note end}], from, content_bytes(whole))
        else
          render_notes(ctx, get_notes_entries(ctx, left, fetch), from)
        end
    end
  end

  # Content reads: every path in ONE statement, cut at the page size on the
  # stored sizes (`Notes.get_notes_within/4`; a note past it is not read).
  # Outlines fetch one note at a time as each entry renders, releasing its
  # content once the entry is built.
  defp get_notes_entries(%{outline?: false} = ctx, paths, _fetch),
    do: Notes.get_notes_within(ctx.user, ctx.vault, paths, ctx.bytes)

  defp get_notes_entries(%{outline?: true}, paths, fetch),
    do: Enum.map(paths, &{&1, fn -> fetch.(&1) end})

  # `entries` is [{path, fetch_fn}] from the cursor's path on. Each note is
  # fetched and rendered before the next. The page ends at the first note that
  # does not fit, so notes keep their order and the cursor is one position. A
  # note that fits a page of its own is never cut (it keeps its content_hash);
  # a longer one starts a page and is cut at a heading (`NotesPage.cut/3`).
  # Links are read afterwards for every rendered note in one batch.
  #
  # `mode` :wire (the MCP reply, `get_notes_wire/3`) escapes each body once
  # for both halves of the reply; once a note is rendered, its plain body
  # stays referenced only as a link source.
  #
  # `read` counts the text decrypted for the call, returned or not, so the
  # reply is followed by a collection when that was a lot.
  defp render_notes(ctx, entries, from, read \\ 0) do
    {rendered, _spent, next, read} =
      entries
      |> Enum.with_index(from.index)
      |> Enum.reduce_while({[], 0, nil, read}, fn {{path, fetch}, index},
                                                  {done, spent, nil, read} ->
        at = if index == from.index, do: from, else: %{index: index, offset: 0, hash: nil}

        note = fetch.()
        read = read + content_bytes(note)

        case render_entry(ctx, path, note, at, ctx.bytes - spent, done == []) do
          {:ok, entry, size} -> {:cont, {[entry | done], spent + size, nil, read}}
          {:cut, entry, next} -> {:halt, {[entry | done], spent, next, read}}
          :next_page -> {:halt, {done, spent, {index, 0, nil}, read}}
          :changed -> {:halt, {:changed, spent, nil, read}}
        end
      end)

    if rendered == :changed do
      ToolError.error(
        :version_conflict,
        "A note changed while you were reading it in parts. Leave cursor out to start over."
      )
    else
      next = next || ctx.after_page
      page_reply(ctx, Enum.reverse(rendered), next && Pager.encode(ctx.scope, next), read)
    end
  end

  defp content_bytes(%{content: content}) when is_binary(content), do: byte_size(content)
  defp content_bytes(_none), do: 0

  defp page_reply(ctx, rendered, next, read) do
    # Half the note text's page (`page_bytes/1`) is kept for the links.
    rendered = if ctx.links, do: with_links(ctx.user, rendered, div(ctx.bytes, 2)), else: rendered

    more =
      if next,
        do: [
          "More remains. Repeat this call with the same arguments and cursor: #{next}"
        ],
        else: []

    # Each entry's text is iodata until here. :plain joins it into the text
    # block (the one copy of every body); :wire keeps the escaped bodies as
    # pieces of one JSON string and escapes only the headers around them.
    texts =
      if rendered == [],
        do: ["No paths were given, so no notes were read."],
        else: Enum.map(rendered, &elem(&1, 0))

    text = Enum.intersperse(texts ++ more, "\n\n---\n\n")

    text =
      if ctx.mode == :wire,
        do: JsonStrings.Text.new(text, read),
        else: IO.iodata_to_binary(text)

    {:ok, text, %{"notes" => Enum.map(rendered, &elem(&1, 1)), "next_cursor" => next}}
  end

  # Every entry costs what it sends (`entry_bytes/2`): 20 download addresses or
  # 20 headers with long paths are kilobytes beside the note text.
  defp render_entry(ctx, path, nil, _at, left, first?) do
    {text, payload} = attachment_entry(ctx, path) || missing_entry(path)
    size = entry_bytes(text, payload)
    if first? or size <= left, do: {:ok, {text, payload, nil}, size}, else: :next_page
  end

  defp render_entry(_ctx, _path, :over_budget, _at, _left, _first?), do: :next_page

  defp render_entry(_ctx, path, :unreadable, _at, _left, _first?) do
    msg = "Not returned: the server could not open this note's stored text."
    {:ok, {"#{path}: #{msg}", %{"path" => path, "found" => true, "error" => msg}, nil}, 0}
  end

  # `at.offset` counts headings here. Links come once, with the first part.
  defp render_entry(%{outline?: true} = ctx, _path, note, at, left, first?) do
    hash = NotesPage.hash(note.content || "")

    if at.offset > 0 and at.hash != hash do
      :changed
    else
      {text, payload, stop} = outline_entry(note, ctx.gate, at.offset, ctx.bytes)
      size = entry_bytes(text, payload)

      if first? or (is_nil(stop) and size <= left) do
        :ok = Opens.opened(ctx.user.id, note.id)
        links = if at.offset == 0 and ctx.links, do: link_source(note, ctx.links)
        entry = {text, Map.put(payload, "found", true), links}
        if stop, do: {:cut, entry, {at.index, stop, hash}}, else: {:ok, entry, size}
      else
        :next_page
      end
    end
  end

  defp render_entry(ctx, _path, note, at, left, first?) do
    content = note.content || ""
    size = byte_size(content)

    cond do
      at.offset == 0 and size <= left ->
        {text, payload} = render_note(note, ctx)
        size = size + entry_bytes("", Map.delete(payload, "content"))

        if first? or size <= left do
          # A read the keyword shadow compare may rank (`Shadow.Opens`); a note
          # left for the next page was not opened.
          :ok = Opens.opened(ctx.user.id, note.id)
          {:ok, {text, payload, link_source(note, ctx.links)}, size}
        else
          :next_page
        end

      not first? ->
        :next_page

      true ->
        with {:ok, part, stop, more} <-
               NotesPage.part(content, at.offset, at.hash, ctx.bytes) do
          :ok = Opens.opened(ctx.user.id, note.id)
          render_part(ctx, note, at, part, stop, more)
        end
    end
  end

  # Part of a note: no content_hash (`partial_read/1`), on the last part too,
  # so a part can never pass write_note's guard as if it were the whole.
  defp render_part(ctx, note, at, part, stop, more) do
    size = byte_size(note.content)
    {text, payload} = render_note(partial_read(note), ctx, part)
    label = "**Part of this note:** bytes #{at.offset + 1} to #{stop} of #{size}\n"
    # Links belong to the note, so they come once, with its first part.
    links = if at.offset == 0 and ctx.links, do: link_source(note, :stored)
    entry = {[label, text], Map.put(payload, "partial", true), links}

    if more,
      do: {:cut, entry, {at.index, stop, more}},
      else: {:ok, entry, byte_size(part)}
  end

  # The larger of the two halves: a client counts the one it reads.
  defp entry_bytes(text, payload),
    do: max(IO.iodata_length(text), byte_size(Engram.Json.encode!(payload)))

  defp missing_entry(path),
    do: {"Note not found: #{path}", %{"path" => path, "found" => false}}

  # A path with no note may be a file: say where to download it. No wait for
  # its copy: this call is one transaction, so its job starts after it.
  defp attachment_entry(ctx, path) do
    with false <- Path.extname(Notes.PathSanitizer.sanitize(path)) in ["", ".md", ".canvas"],
         {text, target} <-
           (case attachment_target(ctx.user, ctx.vault, path, :no_wait) do
              {:ok, text, target} ->
                {text, Map.delete(target, "path")}

              {:preparing, text, retry_s} ->
                {text, %{"status" => "preparing", "retry_after_s" => retry_s}}

              _error ->
                nil
            end) do
      {"**Path:** #{path}\n\n#{text}", %{"path" => path, "found" => true, "attachment" => target}}
    else
      _ -> nil
    end
  end

  # What the links read gets for a rendered note. A whole-note read hands
  # over the text it returns, so outgoing links are parsed from exactly that
  # text (`Links.links_for_notes/2`), not from rows the extract job may not
  # have rewritten yet. A section or an outline reads the stored rows by id.
  # `false` (no links) is never read.
  defp link_source(note, :text), do: Map.take(note, [:id, :vault_id, :path, :content])
  defp link_source(note, _stored_or_none), do: note.id

  defp with_links(user, rendered, room) do
    sources = for {_t, _p, src} <- rendered, src, do: src
    # The cap is shared, so 20 notes cannot return 20 full lists.
    limit = max(10, div(Engram.Links.backlinks_limit(), max(1, length(sources))))
    payloads = links_payloads(user, sources, limit, room)

    Enum.map(rendered, fn
      {text, payload, nil} ->
        {text, payload, nil}

      {text, payload, src} ->
        {links, truncation} = Map.fetch!(payloads, link_id(src))
        {[text, "\n\n", format_links(links, truncation)], Map.merge(payload, links), src}
    end)
  end

  defp link_id(%{id: id}), do: id
  defp link_id(id), do: id

  # `part` is the text to return; the header fields come from the whole note.
  defp render_note(note, ctx, part \\ nil) do
    body = part || note.content || ""
    whole = if ctx.properties?, do: note.content || "", else: ""

    payload =
      note
      |> note_payload()
      |> Map.merge(%{
        "content" => body,
        "found" => true,
        "frontmatter" => FrontmatterEdit.properties(whole)
      })

    if ctx.mode == :wire do
      {piece, content} = JsonStrings.Text.shared(body)
      {get_note_iodata(note, piece), %{payload | "content" => content}}
    else
      {get_note_iodata(note, body), payload}
    end
  end

  # Both reads are user-scoped by the Links context; vault scoping holds
  # because an edge only ever resolves inside its source note's vault
  # (Links.resolve_target/4), so a cross-vault same-named note never binds.
  #
  # `backlinks_for_note/2` is DB-capped; fetching `limit + 1` DISTINCT
  # sources is how we tell "exactly at the cap" apart from "there would have
  # been more" without an unbounded COUNT. `distinct_sources: true` is
  # required here because one source note can carry several edges to the
  # same target, so a raw edge count would over-report truncation.
  # `outgoing`/`attachments`/`unresolved` come from one note's own edges
  # (links_for_note/2, never DB-limited), so their true length is always
  # known and the cap is applied here, after dedup, with an exact overage.
  #
  # `@doc false` and public (not `defp`) only so a test can pass a small
  # `limit` directly instead of manufacturing `Links.backlinks_limit/0` + 1
  # real notes.
  @doc false
  @spec links_payload(map(), map(), pos_integer()) ::
          {map(), {boolean(), non_neg_integer(), non_neg_integer(), non_neg_integer()}}
  def links_payload(user, note, limit \\ Engram.Links.backlinks_limit()),
    do: user |> links_payloads([note.id], limit) |> Map.fetch!(note.id)

  # `links_payload/3` for every note in one batch: two `Links` reads in all,
  # not two per note. `sources` are ids or `link_source/2` maps. When the lists
  # pass `room` bytes, `limit` is halved until they fit; each says what it left
  # out.
  defp links_payloads(user, sources, limit, room \\ :infinity)
  defp links_payloads(_user, [], _limit, _room), do: %{}

  defp links_payloads(user, sources, limit, room) do
    note_ids = Enum.map(sources, &link_id/1)

    backlinks =
      Engram.Links.backlinks_for_notes(user, note_ids, limit: limit + 1, distinct_sources: true)

    outgoing = Engram.Links.links_for_notes(user, sources)

    fit_links(limit, room, fn limit ->
      Map.new(note_ids, fn id ->
        {id, links_entry(Map.fetch!(backlinks, id), Map.fetch!(outgoing, id), limit)}
      end)
    end)
  end

  defp fit_links(limit, room, entries) do
    payloads = entries.(limit)

    if limit == 1 or room == :infinity or
         Enum.sum_by(payloads, fn {_id, {links, _}} -> payload_bytes(links) end) <= room,
       do: payloads,
       else: fit_links(div(limit, 2), room, entries)
  end

  defp links_entry(raw_backlinks, outgoing_edges, limit) do
    backlinks_more? = length(raw_backlinks) > limit

    backlinks =
      raw_backlinks |> Enum.map(& &1.source_path) |> Enum.reject(&is_nil/1) |> Enum.take(limit)

    # Notes and attachments apart: get_notes reads a note path, never an
    # attachment path, so mixing them would invite a failing call.
    {targets, outgoing_extra} = resolved_paths(outgoing_edges, :target_note_id, limit)

    {attachments, attachments_extra} =
      resolved_paths(outgoing_edges, :target_attachment_id, limit)

    {unresolved, unresolved_extra} =
      outgoing_edges
      |> Enum.filter(& &1.dangling)
      |> Enum.map(& &1.target_text)
      |> Enum.uniq()
      |> cap(limit)

    links = %{
      "backlinks" => backlinks,
      "outgoing" => targets,
      "attachments" => attachments,
      "unresolved" => unresolved,
      "links_truncated" =>
        backlinks_more? or outgoing_extra > 0 or attachments_extra > 0 or unresolved_extra > 0
    }

    {links, {backlinks_more?, outgoing_extra, attachments_extra, unresolved_extra}}
  end

  # Deduped `target_path`s of the edges resolved to a note (`:target_note_id`)
  # or an attachment (`:target_attachment_id`), capped.
  defp resolved_paths(edges, id_key, limit) do
    edges
    |> Enum.filter(&Map.get(&1, id_key))
    |> Enum.map(& &1.target_path)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> cap(limit)
  end

  # Slices a deduped list to `limit`, returning {sliced, extra} where `extra`
  # is the exact count of items dropped (0 when nothing was dropped).
  defp cap(list, limit) do
    count = length(list)
    if count > limit, do: {Enum.take(list, limit), count - limit}, else: {list, 0}
  end

  # Public + `@doc false` alongside `links_payload/3`, so a test can render
  # the text for a `links_payload/3` call made with a small injected limit.
  @doc false
  @spec format_links(
          map(),
          {boolean(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ) :: String.t()
  def format_links(links, {backlinks_more?, outgoing_extra, attachments_extra, unresolved_extra}) do
    Enum.join(
      [
        "Backlinks: " <> suffixed(links["backlinks"], backlinks_more?),
        "Links to: " <> suffixed(links["outgoing"], outgoing_extra),
        "Attachments: " <> suffixed(links["attachments"], attachments_extra),
        "Unresolved: " <> suffixed(links["unresolved"], unresolved_extra)
      ],
      "\n"
    )
  end

  # `more` is `true` when the count past the cap is unknown (backlinks, from
  # the limit+1 probe), a positive integer when it is known exactly
  # (outgoing/attachments/unresolved), or `false`/`0` when the list was not
  # truncated.
  defp suffixed(items, true), do: list_or_none(items) <> ", and more"

  defp suffixed(items, more) when is_integer(more) and more > 0,
    do: list_or_none(items) <> ", and #{more} more"

  defp suffixed(items, _), do: list_or_none(items)

  defp list_or_none([]), do: "none"
  defp list_or_none(items), do: Enum.join(items, ", ")

  # A parse refusal (busy, timeout, invalid UTF-8) is a per-note `error`
  # entry, so one note does not fail a whole multi-path call.
  # The headings from the `from`th on that fit `max` bytes, and where the rest
  # starts (nil at the end).
  defp outline_entry(note, gate, from, max) do
    base = note |> partial_read() |> note_payload() |> Map.delete("content")

    case Sections.headings(note.content || "", gate) do
      {:ok, hs} ->
        outline_ok(note, base, hs, from, max)

      {:error, reason} ->
        msg = section_error(nil, reason)
        {"**Path:** #{note.path}\n#{msg}", Map.put(base, "error", msg), nil}
    end
  end

  defp outline_ok(note, base, hs, from, max) do
    {outline, next} =
      hs
      |> Enum.map(&%{"level" => &1.level, "heading" => &1.text})
      |> Page.take(from, &payload_bytes/1, max)

    lines =
      if outline == [],
        do: ["(no headings)"],
        else:
          Enum.map(outline, &(String.duplicate("  ", &1["level"] - 1) <> "- " <> &1["heading"]))

    {Enum.join(["**Path:** #{note.path}" | lines], "\n"), Map.put(base, "outline", outline), next}
  end

  defp vault_payload(v) do
    payload = %{
      "id" => to_string(v.id),
      "name" => v.name,
      "slug" => v.slug,
      "is_default" => v.is_default
    }

    if sync_blocked?(v),
      do: Map.put(payload, "sync_blocked", "plugin_upgrade_required"),
      else: payload
  end

  # The vault's Obsidian plugin last reported a version below the floor, so
  # its sync joins are refused (`EngramWeb.ChannelGate`) and new edits in
  # Obsidian never reach Engram.
  defp sync_blocked?(vault), do: Engram.Vaults.plugin_sync_blocked?(vault)

  defp sync_blocked_note(v) do
    if sync_blocked?(v),
      do:
        " — sync blocked: tell the user to update the Engram Vault Sync plugin in Obsidian " <>
          "to #{Engram.ClientGate.minimum(%{id: v.user_id}).min} or later (Settings > Community plugins); " <>
          "this vault is on #{v.plugin_version}.",
      else: ""
  end

  # With the widget on, a host that renders MCP Apps shows the upload box with
  # the result, and one that does not shows only this text. The model cannot
  # tell which, so the text covers both without a question to the user.
  # Where to go when the chat cannot hand us its files: the upload link when
  # it is on, else the REST routes.
  defp upload_link_pointer do
    if UploadLinks.enabled?(),
      do: "Call upload_attachment so the user can upload the files from their device instead.",
      else: "Call upload_attachment with source \"agent\" for the other way to upload."
  end

  @doc """
  What to do when `import_chat_files` got file IDs or names in place of file
  objects: the server cannot turn either into a download.
  """
  @spec unlinked_chat_files_message() :: String.t()
  def unlinked_chat_files_message do
    "files: these are file IDs or names without download links, so Engram cannot fetch them. " <>
      "Sending the same values again will not help. Only ChatGPT fills `files` from a chat: there, " <>
      "ask the user to attach the files to a message in this chat, then import them from there. " <>
      "If that fails too, or in any other app: " <>
      upload_link_pointer()
  end

  # Polls the import's results until every file ended or the wait is over
  # (`:remote_import_wait_ms`, default 20 s), once a second.
  defp await_import(user, vault, link, files) do
    alias Engram.Attachments.RemoteImport

    wait = Application.get_env(:engram, :remote_import_wait_ms, 20_000)
    deadline = System.monotonic_time(:millisecond) + wait
    ids = Enum.map(files, & &1["file_id"])

    Stream.repeatedly(fn -> RemoteImport.status(user, vault, link) end)
    |> Enum.reduce_while(nil, fn statuses, _acc ->
      by_id = Map.new(statuses, &{&1["file_id"], &1})

      open? =
        Enum.any?(ids, &(not RemoteImport.terminal?(get_in(by_id, [&1, "status"]) || "pending")))

      if open? and System.monotonic_time(:millisecond) < deadline do
        Process.sleep(min(1_000, max(deadline - System.monotonic_time(:millisecond), 0)))
        {:cont, by_id}
      else
        {:halt, by_id}
      end
    end)
  end

  # Where the files really go: the same files called again with another folder
  # are the same import, still into the first one.
  defp import_folder(user, link, requested) do
    with {:error, _} <- UploadLinks.folder(user, link),
         {:error, _} <- UploadLinks.clean_folder(requested) do
      ""
    else
      {:ok, folder} -> folder
    end
  end

  defp import_reply(folder, files, names, by_id) do
    alias Engram.Attachments.RemoteImport

    rows =
      Enum.map(files, fn f ->
        status = get_in(by_id, [f["file_id"], "status"]) || "pending"
        %{"file_id" => f["file_id"], "name" => names[f["file_id"]], "status" => status}
      end)

    done? = Enum.all?(rows, &RemoteImport.terminal?(&1["status"]))
    stored = Enum.count(rows, &RemoteImport.success?(&1["status"]))

    lines =
      Enum.map(rows, fn r ->
        "- #{r["name"] || r["file_id"]}: #{import_status_text(r["status"])}"
      end)

    lead =
      if done?,
        do:
          "Import finished: #{stored} of #{length(rows)} files saved to #{import_folder_label(folder)}.",
        else:
          "Still importing into #{import_folder_label(folder)}. Call import_chat_files again with the " <>
            "same files in a few seconds for the result."

    {:ok, Enum.join([lead | lines], "\n"),
     %{"folder" => folder, "done" => done?, "files" => rows}}
  end

  defp import_folder_label(""), do: "the vault root"
  defp import_folder_label(folder), do: folder

  defp import_status_text("committed"), do: "saved"
  defp import_status_text("sealing"), do: "saved (finishing in the background)"
  defp import_status_text("pending"), do: "importing"
  defp import_status_text("waiting"), do: "queued behind other large uploads"
  defp import_status_text("exists"), do: "not saved: a file with that name already exists"

  defp import_status_text("note_path"),
    do: "not saved: .md and .canvas files are notes; use create_note or write_note"

  defp import_status_text("folders_cap_reached"),
    do:
      "not saved: this vault is at the plan's folder limit; use a folder it already has, " <>
        "or delete one first"

  defp import_status_text("storage_cap_reached"),
    do: "not saved: the plan's attachment storage is full; delete files to make room"

  defp import_status_text("link_limit"),
    do:
      "not saved: this import reached its own size limit, not the plan's; " <>
        "call import_chat_files again with the files that are left"

  defp import_status_text("executable_refused"), do: "refused: executables are not allowed"

  defp import_status_text("attachment_must_be_text"),
    do: "refused: this plan stores text files only, not images, PDFs or media"

  defp import_status_text("too_large"), do: "refused: larger than the plan's file size limit"

  defp import_status_text("too_large_for_import"),
    do: "too large to import from the chat; use upload_attachment for this file"

  defp import_status_text("source_expired"),
    do: "the chat's link expired; call import_chat_files again with the same files"

  defp import_status_text(code) when code in ~w(link_refused owner_refused),
    do:
      "refused: its download link is not on one of ChatGPT's file servers; " <>
        "use upload_attachment for this file"

  defp import_status_text("owner_unchecked"),
    do:
      "not saved: could not confirm that its download link is on one of ChatGPT's file " <>
        "servers; call import_chat_files again later, or use upload_attachment for this file"

  defp import_status_text("gone"),
    do: "no longer in the vault; call import_chat_files again with the same files to import it"

  defp import_status_text(code), do: "not saved (#{code})"

  defp upload_link_lead(url) do
    if UploadLinks.enabled?(:widget),
      do:
        "Tell the user to drop their files in the upload box shown with this result, or, " <>
          "if no box appears, to open this link: #{url}",
      else: "Give the user this link: #{url}"
  end
end
