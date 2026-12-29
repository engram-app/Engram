defmodule EngramWeb.FoldersController do
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias Engram.Folders
  alias Engram.Folders.Wire
  alias Engram.Notes
  alias EngramWeb.BatchOps
  alias EngramWeb.Plugs.Halt
  alias EngramWeb.Schemas

  action_fallback EngramWeb.FallbackController

  operation(:index,
    operation_id: "folders-index",
    summary: "List folders",
    description:
      "Returns every folder in the current vault with its note count, plus a stable marker id " <>
        "and parent id so clients can rebuild the folder hierarchy. Derived (no-marker) folders " <>
        "and the root return a null id and are not eligible as parents.",
    tags: ["Folders"],
    responses: [ok: {"Folders", "application/json", Schemas.FoldersResponse}]
  )

  def index(conn, _params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    # Headless Tree needs stable folder identity (marker id) + parent id to
    # rebuild the hierarchy without string-path prefix matching. Root ("")
    # and derived (no-marker) folders return id=nil and are skipped as
    # parent candidates. Shared with VaultTreeController — see
    # Notes.folders_payload/2 moduledoc for why it's not duplicated here.
    json(conn, %{folders: Notes.folders_payload(user, vault)})
  end

  operation(:explicit,
    operation_id: "folders-explicit",
    summary: "List explicitly-created (empty-capable) folders",
    description:
      "Returns the names of folders that were created explicitly (via a folder marker) and can " <>
        "therefore exist while empty, as opposed to folders merely derived from note paths.",
    tags: ["Folders"],
    responses: [ok: {"Folder names", "application/json", Schemas.FolderNamesResponse}]
  )

  def explicit(conn, _params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault
    {:ok, names} = Notes.list_explicit_folders(user, vault)
    json(conn, %{folders: Enum.map(names, &%{name: &1})})
  end

  operation(:list,
    operation_id: "folders-list",
    summary: "List notes in a folder (metadata only)",
    description:
      "Returns metadata (no content) for the notes in the folder named by the required `folder` " <>
        "query param, one page at a time (`cursor`, `limit`; follow `next_cursor` until null, `truncated` says more remain; ordered by id). Returns 400 " <>
        "when the param is missing or the cursor is invalid.",
    tags: ["Folders"],
    parameters:
      [folder: [in: :query, type: :string, required: true, description: "Folder path"]] ++
        EngramWeb.Schemas.Paging.parameters(),
    responses: [
      ok: {"Folder notes", "application/json", Schemas.FolderListResponse},
      bad_request: {"Missing folder param or bad cursor", "application/json", Schemas.Error}
    ]
  )

  def list(conn, %{"folder" => folder} = params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    case Notes.list_notes_in_folder_page(user, vault, folder, Engram.Pager.rest_opts(params)) do
      {:ok, %{notes: notes, next_cursor: next}} ->
        json(
          conn,
          Map.merge(
            %{folder: folder, notes: Enum.map(notes, &note_summary/1)},
            Engram.Pager.page_meta(next)
          )
        )

      {:error, :invalid_cursor} ->
        conn |> put_status(400) |> json(%{error: "invalid_cursor"})
    end
  end

  def list(conn, _params) do
    conn |> put_status(400) |> json(%{error: "folder parameter is required"})
  end

  operation(:list_notes,
    operation_id: "folders-list-notes",
    summary: "List notes in a folder by id (metadata only)",
    description:
      "Returns metadata (no content) for the notes in the folder identified by its marker UUID, " <>
        "one page at a time (`cursor`, `limit`; follow `next_cursor` until null, `truncated` says more remain; ordered by id). Returns 400 for a " <>
        "malformed UUID or invalid cursor and 404 when no such folder exists.",
    tags: ["Folders"],
    parameters:
      [id: [in: :path, type: :string, required: true, description: "Folder UUID"]] ++
        EngramWeb.Schemas.Paging.parameters(),
    responses: [
      ok: {"Folder notes", "application/json", Schemas.FolderNotesResponse},
      bad_request: {"Invalid UUID", "application/json", Schemas.Error},
      not_found: {"No such folder", "application/json", Schemas.Error},
      service_unavailable: Schemas.MessageError.key_unavailable()
    ]
  )

  def list_notes(conn, %{"id" => id_str} = params) do
    with {:ok, id} <- Ecto.UUID.cast(id_str),
         {:ok, %{notes: notes, next_cursor: next}} <-
           Notes.list_folder_notes_by_id(
             conn.assigns.current_user,
             conn.assigns.current_vault,
             id,
             Engram.Pager.rest_opts(params)
           ) do
      json(
        conn,
        Map.merge(%{notes: Enum.map(notes, &note_summary/1)}, Engram.Pager.page_meta(next))
      )
    else
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not_found"})
      {:error, :invalid_cursor} -> conn |> put_status(400) |> json(%{error: "invalid_cursor"})
      :error -> conn |> put_status(400) |> json(%{error: "bad_id"})
      # The key: 503 from the fallback while it may still load.
      {:error, _reason} = err -> err
    end
  end

  operation(:create,
    operation_id: "folders-create",
    summary: "Create a folder",
    description:
      "Creates an explicit folder marker so the folder can exist while empty. Returns 201 with " <>
        "the folder (count 0). Rejected with 422 and a `code`: `empty` (empty or root path), " <>
        "`tool_folder` (a folder only developer tools make, such as `node_modules`) or " <>
        "`folder_limit` (the vault holds as many folders as the plan allows).",
    tags: ["Folders"],
    request_body:
      {"Folder path", "application/json", Schemas.CreateFolderRequest, required: true},
    responses: [
      created: {"Created", "application/json", Schemas.FolderResponse},
      unprocessable_entity: {"Folder refused", "application/json", Schemas.MessageError},
      too_many_requests:
        {"`rate_limited`: the per-user folder-create budget is spent, or too many creates " <>
           "are in flight; retry after " <>
           "`retry-after` seconds", "application/json", Schemas.Error}
    ]
  )

  def create(conn, %{"folder" => folder}) when is_binary(folder) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    case Folders.create_markers(user, vault, [folder]) do
      {:ok, %{folders: [%{name: name}]}} ->
        # `folders`: the folder-op wire's chain, only while its switch is on.
        body =
          Map.merge(%{folder: %{name: name, count: 0}}, Wire.created_reply(user, vault, name))

        conn |> put_status(:created) |> json(body)

      {:ok, %{reason: reason}} ->
        conn
        |> put_status(422)
        |> json(%{error: Folders.refusal_message(reason), code: reason})

      {:error, {:rate_limited, retry_after_ms}} ->
        Halt.rate_limited(conn, retry_after_ms)

      {:error, reason} ->
        folder_error(conn, reason)
    end
  end

  def create(conn, _params) do
    conn |> put_status(422) |> json(%{error: "folder parameter is required"})
  end

  operation(:batch_create,
    operation_id: "folders-batch-create",
    summary: "Create many folders",
    description:
      "Creates explicit folder markers for up to 500 folders in one transaction and returns 201 " <>
        "with one entry per distinct input: the `input` as sent and the `name` it was stored " <>
        "under. Idempotent per folder like `POST /folders`. Paths are sanitized (traversal " <>
        "segments and illegal characters stripped). Inputs that sanitize to the root, name a " <>
        "folder only developer tools make, or are past the plan's folder limit are listed in " <>
        "`rejected` and create nothing. More than 500 entries is rejected with 422.",
    tags: ["Folders"],
    request_body:
      {"Folder paths", "application/json", Schemas.BatchCreateFoldersRequest, required: true},
    responses: [
      created: {"Created", "application/json", Schemas.BatchCreateFoldersResponse},
      unprocessable_entity:
        {"Invalid input or too many folders", "application/json", Schemas.Error},
      too_many_requests:
        {"`rate_limited`: the per-user folder-create budget is spent, or too many creates " <>
           "are in flight (one unit per call); " <>
           "retry after `retry-after` seconds", "application/json", Schemas.Error}
    ]
  )

  def batch_create(conn, %{"folders" => folders}) when is_list(folders) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    with true <- Enum.all?(folders, &is_binary/1),
         {:ok, %{folders: entries, rejected: rejected}} <-
           Folders.create_markers(user, vault, folders) do
      # `input` echoes what the client sent and `name` is what was stored, so a
      # client can map a folder the sanitizer rewrote to its server name.
      conn
      |> put_status(:created)
      |> json(%{
        folders: Enum.map(entries, &%{input: &1.input, name: &1.name, count: 0}),
        rejected: rejected
      })
    else
      false ->
        conn |> put_status(422) |> json(%{error: "folders must be strings"})

      {:error, :batch_too_large} = too_large ->
        EngramWeb.FallbackController.call(conn, too_large)

      {:error, {:rate_limited, retry_after_ms}} ->
        Halt.rate_limited(conn, retry_after_ms)

      {:error, reason} ->
        folder_error(conn, reason)
    end
  end

  def batch_create(conn, _params) do
    conn |> put_status(422) |> json(%{error: "folders parameter must be a list"})
  end

  operation(:delete,
    operation_id: "folders-delete",
    summary: "Delete a folder by path",
    description:
      "Removes the folder marker for the given path. Idempotent — deleting a non-existent or " <>
        "never-encrypted folder still returns 204. Pass `recursive=true` to also delete every " <>
        "note and attachment under the path — required to remove a folder that has no marker " <>
        "of its own (one the server only derives from the paths of the notes inside it).",
    tags: ["Folders"],
    parameters: [
      path: [in: :path, type: :string, required: true, description: "Folder path"],
      recursive: [
        in: :query,
        type: :string,
        required: false,
        description:
          "\"true\" also deletes every note and attachment under the path. Omit for " <>
            "marker-only. Declared as a string, not a boolean, because nothing casts " <>
            "query params here — a value this does not recognize would silently no-op " <>
            "a destructive call."
      ]
    ],
    responses: [no_content: "Deleted (empty body)"]
  )

  def delete(conn, %{"path" => path_segments} = params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault
    folder = Enum.map_join(path_segments, "/", &URI.decode/1)

    if truthy?(params["recursive"]) do
      delete_recursive(conn, user, vault, folder)
    else
      delete_marker_only(conn, user, vault, folder)
    end
  end

  # Accept the spellings a real client actually sends. An unrecognized value
  # falls through to marker-only and answers 204 having deleted nothing, so
  # being strict here buys a silent no-op on a destructive endpoint.
  defp truthy?(v) when is_binary(v), do: String.downcase(v) in ~w(true 1 yes)
  defp truthy?(true), do: true
  defp truthy?(_), do: false

  # Most folders have no marker row of their own — the server derives them from
  # the paths of the notes inside. Clearing a marker that was never there
  # deletes nothing, so the folder re-derives from those same notes on the very
  # next list and the client watches it come back. `recursive: true` deletes the
  # contents, which is the only thing that actually removes a derived folder.
  defp delete_recursive(conn, user, vault, folder) do
    case Folders.delete(user, vault, folder, recursive: true) do
      # Broadcast on every success, including 0/0. `Folders.delete/4` reports
      # content counts only, so 0/0 cannot distinguish "nothing was there" from
      # "a nested empty marker was cleared", and a broadcast on the former
      # costs nothing. The plugin's `folders.batch` handler reads only a
      # rename's `from` and `folder`, so for a delete it re-polls GET /folders/explicit and
      # trashes only a folder the server no longer lists AND that is empty on
      # disk (see `syncExplicitFolders` in plugin/src/sync.ts). A phantom
      # event is one extra GET, not a lost local folder.
      {:ok, _counts} ->
        Folders.broadcast_batch(user, vault, %{op: "delete", folder: folder})
        send_resp(conn, 204, "")

      {:error, :no_dek} ->
        send_resp(conn, 204, "")

      {:error, :root_delete_refused} ->
        conn |> put_status(422) |> json(%{error: "Refusing to delete the vault root."})

      # An attachment heal conflict (`Engram.Attachments.settle/3`): retryable.
      {:error, :conflict} = err ->
        EngramWeb.FallbackController.call(conn, err)

      {:error, reason} ->
        folder_error(conn, reason)
    end
  end

  defp delete_marker_only(conn, user, vault, folder) do
    # Idempotent: treat :no_dek (user never encrypted anything) as "nothing to delete".
    case Notes.delete_folder_marker(user, vault, folder) do
      {:ok, :deleted} ->
        # Tell connected devices (plugin/web) to drop the folder live instead of
        # waiting for their next pull. Only on a REAL delete — broadcasting on a
        # no-op (:not_found) would fan out a phantom "delete folder" that triggers
        # spurious client resyncs (and, plugin-side, a folder-delete echo).
        Folders.broadcast_batch(user, vault, %{op: "delete", folder: folder})

        send_resp(conn, 204, "")

      {:ok, :not_found} ->
        send_resp(conn, 204, "")

      {:error, :no_dek} ->
        send_resp(conn, 204, "")

      {:error, reason} ->
        folder_error(conn, reason)
    end
  end

  operation(:rename,
    operation_id: "folders-rename",
    summary: "Rename / move a folder",
    description:
      "Renames or moves a folder from `old_path` to `new_path`, re-homing every note beneath it, " <>
        "and returns the affected note count. Returns 404 when the source folder does not exist, " <>
        "409 when the target path is already occupied, and 503 `folder_unavailable` (with " <>
        "`Retry-After`) when the folder cannot be moved right now: retry later.",
    tags: ["Folders"],
    request_body: {"Old + new path", "application/json", Schemas.RenameRequest, required: true},
    responses: [
      ok: {"Renamed", "application/json", Schemas.FolderRenameResponse},
      not_found: {"No such folder", "application/json", Schemas.Error},
      conflict: {"Target exists", "application/json", Schemas.Error},
      unprocessable_entity: {"Target path cleans to nothing", "application/json", Schemas.Error},
      service_unavailable: {"Cannot move it right now", "application/json", Schemas.Error}
    ]
  )

  def rename(conn, %{"old_path" => old_path, "new_path" => new_path}) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    case Folders.rename(user, vault, old_path, new_path) do
      {:ok, %{notes: 0, attachments: 0, folders: 0}} ->
        conn |> put_status(404) |> json(%{error: "folder not found"})

      {:ok, %{notes: count, attachments: att_count}} ->
        json(conn, %{
          renamed: true,
          old_path: old_path,
          new_path: new_path,
          count: count,
          attachments: att_count
        })

      # A refusal that clears on its own (`Folders.rename/5`): not "already
      # exists". 503, so `EngramWeb.Plugs.RetryAfter` adds a Retry-After.
      {:error, :folder_unavailable} ->
        conn |> put_status(503) |> json(%{error: "folder_unavailable"})

      # :conflict → 409, anything else → 500 internal, via action_fallback.
      {:error, _} = error ->
        error
    end
  end

  # ---------------------------------------------------------------------------
  # Batch ops
  # ---------------------------------------------------------------------------
  #
  # Idempotency: the X-Idempotency-Key header is required (enforced by
  # EngramWeb.Plugs.IdempotencyKey before this action runs). On success we
  # cache the (status, body) tuple so a retry within the TTL replays the
  # exact response without re-executing the transaction. The plug short-
  # circuits replays before they reach us.
  #
  # Note: PubSub broadcast still lives in the action (post-commit). If the
  # commit succeeds but the broadcast crashes, the cache is already set, so
  # a retry returns the cached 200 but does NOT re-broadcast. Tracked as a
  # follow-up (after-commit hook).

  operation(:batch_delete,
    operation_id: "folders-batch-delete",
    summary: "Delete folders by id (idempotent)",
    description:
      "Deletes multiple folders by marker id in a single transaction and returns the deleted " <>
        "count. Requires the `X-Idempotency-Key` header — a retry within the TTL replays the cached " <>
        "result. Returns 404/409 (with the offending `item_id`) if any id is missing or conflicts.",
    tags: ["Folders"],
    request_body: {"Folder ids", "application/json", Schemas.BatchIdsRequest, required: true},
    responses: [
      ok: {"Deleted count", "application/json", Schemas.DeletedCount},
      bad_request: {"Invalid ids", "application/json", Schemas.Error},
      not_found: {"Some ids not found", "application/json", Schemas.Error},
      conflict: {"Conflict", "application/json", Schemas.Error}
    ]
  )

  def batch_delete(conn, %{"ids" => ids}) when is_list(ids) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    case BatchOps.parse_uuid_list(ids) do
      :error ->
        conn |> put_status(400) |> json(%{error: "invalid_ids"})

      {:ok, ids} ->
        # Errors fall through to the action_fallback: {:not_found, id}/
        # {:conflict, id} render with item_id; the attachment-leg BARE atoms
        # (Bug 1 — the offender is a file path, not a folder UUID) render
        # without item_id; anything else → 500 internal.
        with {:ok, %{notes: n, attachments: a}} <- Folders.batch_delete(user, vault, ids) do
          body = %{deleted: n, deleted_attachments: a}

          EngramWeb.Plugs.IdempotencyKey.remember(conn, %{status: 200, body: body})

          Folders.broadcast_batch(user, vault, %{op: "delete", ids: ids})
          json(conn, body)
        end
    end
  end

  def batch_delete(conn, _params) do
    conn |> put_status(400) |> json(%{error: "missing required param: ids"})
  end

  operation(:batch_move,
    operation_id: "folders-batch-move",
    summary: "Move folders under a new parent (idempotent)",
    description:
      "Re-parents multiple folders under `target_parent_id` (or the literal `\"root\"` for top " <>
        "level) in one transaction and returns the moved count. Requires the `X-Idempotency-Key` " <>
        "header. Returns 404 for a missing id and 409 (with `item_id`) on a conflict or a cycle.",
    tags: ["Folders"],
    request_body:
      {"Ids + target parent", "application/json", Schemas.BatchMoveFoldersRequest, required: true},
    responses: [
      ok: {"Moved count", "application/json", Schemas.MovedCount},
      bad_request: {"Invalid input", "application/json", Schemas.Error},
      not_found: {"Some ids not found", "application/json", Schemas.Error},
      conflict: {"Conflict", "application/json", Schemas.Error},
      unprocessable_entity: {"Target path cleans to nothing", "application/json", Schemas.Error}
    ]
  )

  # Re-parent under a folder PATH — works for a derived parent (no marker).
  # Notes.batch_move_folders/4 sanitizes the target (PathSanitizer.sanitize_target/1);
  # one that cleans to nothing is a 422 via the fallback.
  def batch_move(conn, %{"ids" => ids, "target_parent" => folder})
      when is_list(ids) and is_binary(folder) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    case BatchOps.parse_uuid_list(ids) do
      {:ok, ids} ->
        result = Folders.batch_move(user, vault, ids, {:path, folder})
        send_move_result(conn, user, vault, ids, result, %{target_parent: folder})

      :error ->
        conn |> put_status(400) |> json(%{error: "invalid_ids"})
    end
  end

  def batch_move(conn, %{"ids" => ids, "target_parent_id" => tgt}) when is_list(ids) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    with {:ok, ids} <- BatchOps.parse_uuid_list(ids),
         {:ok, tgt} <- BatchOps.parse_move_target(tgt) do
      result = Folders.batch_move(user, vault, ids, tgt)
      send_move_result(conn, user, vault, ids, result, %{target_parent_id: tgt})
    else
      :error -> conn |> put_status(400) |> json(%{error: "invalid_ids"})
    end
  end

  def batch_move(conn, _params) do
    conn
    |> put_status(400)
    |> json(%{error: "missing required params: ids, and target_parent or target_parent_id"})
  end

  # Shared response for both move variants. `broadcast_extra` carries the new
  # parent (target_parent path or target_parent_id) to peer sessions.
  defp send_move_result(conn, user, vault, ids, result, broadcast_extra) do
    case result do
      {:ok, %{notes: n, attachments: a}} ->
        body = %{moved: n, moved_attachments: a}

        EngramWeb.Plugs.IdempotencyKey.remember(conn, %{
          status: 200,
          body: body
        })

        Folders.broadcast_batch(user, vault, Map.merge(%{op: "move", ids: ids}, broadcast_extra))

        json(conn, body)

      # Bespoke shape (single occurrence) — stays inline per the fallback
      # contract.
      {:error, {:cycle, id}} ->
        conn |> put_status(409) |> json(%{error: "cycle", item_id: id})

      # The rest falls through to the action_fallback: {:not_found, id}/
      # {:conflict, id} render with item_id; attachment-leg BARE atoms
      # (Bug 1 + Bug 5 — the offender is a file path, not a folder UUID)
      # render without item_id; anything else → 500 internal.
      {:error, _} = error ->
        error
    end
  end

  # A transient DEK failure is the shared retryable 503.
  defp folder_error(conn, reason) do
    if Engram.Crypto.transient_dek_error?(reason),
      do: EngramWeb.FallbackController.call(conn, {:error, reason}),
      else: conn |> put_status(500) |> json(%{error: format_error(reason)})
  end

  # Low-cardinality error formatter for JSON responses; avoids inspect/1 leaking term shape.
  defp format_error(%{__exception__: true} = e), do: Exception.message(e)
  defp format_error(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp format_error(binary) when is_binary(binary), do: binary
  defp format_error(_), do: "internal_error"

  defp note_summary(note) do
    %{
      id: note.id,
      path: note.path,
      title: note.title,
      folder: note.folder || "",
      tags: note.tags || [],
      version: note.version,
      mtime: Engram.FileTime.mtime(note),
      created_at: note.created_at,
      updated_at: note.updated_at
    }
  end
end
