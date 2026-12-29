defmodule Engram.Folders.Wire do
  @moduledoc """
  The plugin's folder-op wire (#2523, stage S4). Always on since release Q2:
  a folder move writes one folder row and no note row
  (`Engram.Folders.WriteStop`), so clients learn it from `folder_changed`
  and the manifest's `folders`. The `folder_ops` switch that gated it is no
  longer read (`Engram.ServiceConfig.Overrides` keeps the key so a flags
  file that still sets it, for a rollback to a release before Q2, loads
  cleanly). The join reply's `features.folder_ops` is always true.

  Inbound, `folder_op {op, op_id, folder_id, parent_id, name}` (`apply_op/4`):

    * `"move"`: an absolute target (`parent_id` nil is the root). It runs
      `Engram.Folders.rename/5` (one folder row, no note row) and acks
      `%{seq: seq}`. A move to where the folder already is acks the current
      seq and writes nothing. A live folder at the target with nothing
      directly in it is merged into (the cascade). Refusals: `"conflict"` (a
      DIFFERENT live folder with a note or marker directly in it holds the
      target, or the write stop cannot serve the move, which the plugin
      answers with its per-file fallback), `"cycle"` (into its own
      subtree; re-checked inside the write transaction under the vault seq
      lock), `"not_found"` (the folder or parent has no live row),
      `"invalid_name"` (not one path segment, or it sanitizes to nothing).
    * `"create"`: find-or-create by `(parent, name)`, like `Rows.ensure/4`
      for every other writer: an existing folder of that name is the same
      folder, never a conflict. Refusals: `"invalid_name"`, `"folder_limit"`
      (the plan's cap on folders), `"tool_folder"` (`ToolFolders`).

  Both ack `%{folder_id: id, seq: seq}`.

  `op_id` is for logs only (no dedupe table): a replay is safe because both
  ops are absolute.

  Outbound, after a folder op from any surface (plugin, web, MCP; `changed/4`
  is called from `Engram.Folders`), on the vault's `sync:` topic:

    * ONE `folder_changed {folder_id, parent_id, name, seq, deleted,
      device_id}` per folder whose place changed (not its descendants);
      `device_id` is the originating socket's, so the plugin drops its echo.
    * ONE `note_changed {event_type: "upsert", kind: "note", path}` nudge with
      no id, content, hash or seq: plugins 1.36.0 to 1.39.2 answer it with a
      seq catch-up. `path` is the folder's new path and never ends in `.md`
      or `.canvas` (that would route it down the plugin's CRDT branch).

  Today's per-note events keep flowing; these are additive.

  Read side: the sync manifest carries `folders: [{id,
  parent_id, name}]` (every live folder, root parent null) and a
  `folder_id` and `name` per note (`manifest_rows/1`, `manifest/3`), and the
  `crdt_create` reply
  carries the note's `folder_id` (`create_reply/1`). Root is null, never a row.
  """

  alias Engram.Crypto
  alias Engram.Folders
  alias Engram.Folders.Rows
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Location, PathSanitizer}
  alias Engram.Repo
  alias Engram.Sync.Broadcast
  alias Engram.Vaults

  require Logger

  @type reply :: {:ok, map()} | {:error, String.t()}

  @doc "Applies one inbound `folder_op` for `device_id`."
  @spec apply_op(map(), map(), map(), String.t() | nil) :: reply()
  def apply_op(user, vault, payload, device_id) do
    reply =
      case Crypto.ensure_user_dek(user) do
        {:ok, user} -> do_apply(user, vault, payload, device_id)
        {:error, _} -> {:error, "failed"}
      end

    log(vault, payload, reply)
    reply
  end

  defp do_apply(user, vault, %{"op" => "move"} = p, device_id) do
    with {:ok, id} <- cast_id(p["folder_id"]),
         {:ok, parent} <- cast_parent(p["parent_id"]),
         {:ok, name} <- cast_name(p["name"]),
         {:ok, from} <- path_of(user, vault, id),
         {:ok, target} <- target(user, vault, parent, name) do
      if target == from,
        do: {:ok, %{folder_id: id, seq: Vaults.current_seq(user.id, vault.id)}},
        else: move(user, vault, {id, parent}, from, target, device_id)
    end
  end

  defp do_apply(user, vault, %{"op" => "create"} = p, device_id) do
    with {:ok, parent} <- cast_parent(p["parent_id"]),
         {:ok, name} <- cast_name(p["name"]),
         {:ok, target} <- target(user, vault, parent, name) do
      case Folders.create_markers(user, vault, [target], origin_device_id: device_id) do
        {:ok, %{folders: [_]}} ->
          {id, seq} =
            Repo.with_tenant!(user.id, fn ->
              {Rows.ids_by_path(user, vault.id, [target])[target],
               Vaults.raw_current_seq(vault.id)}
            end)

          # nil: a move emptied the path between the create and this read.
          # `conflict` makes the client retry, never an ok with no id.
          if id, do: {:ok, %{folder_id: id, seq: seq}}, else: {:error, "conflict"}

        {:ok, %{reason: reason}} when reason in [:folder_limit, :tool_folder] ->
          {:error, Atom.to_string(reason)}

        {:ok, _rejected} ->
          {:error, "invalid_name"}

        {:error, {:rate_limited, _}} ->
          {:error, "rate_limited"}

        {:error, _} ->
          {:error, "failed"}
      end
    end
  end

  defp do_apply(_user, _vault, _payload, _device_id), do: {:error, "bad_frame"}

  # The ids are resolved to paths before the folder lock and the move runs by
  # path. `expect:` re-checks both ids under the lock, so a move racing in
  # between is refused `not_found` (the client re-resolves and retries)
  # instead of moving whatever now sits at those paths.
  defp move(user, vault, {id, _parent} = expect, from, target, device_id) do
    case Folders.rename(user, vault, from, target, origin_device_id: device_id, expect: expect) do
      {:ok, %{seq: seq}} when is_integer(seq) -> {:ok, %{folder_id: id, seq: seq}}
      # No seq was read with the write (the user's key could not be read).
      {:ok, _} -> {:ok, %{folder_id: id, seq: Vaults.current_seq(user.id, vault.id)}}
      {:error, :conflict} -> {:error, "conflict"}
      {:error, :not_found} -> {:error, "not_found"}
      {:error, :invalid_path} -> {:error, "cycle"}
      # Clears on its own: the plugin retries `failed` with backoff, then
      # falls back per file (plugin/src/folder-ops.ts `RETRIED_REFUSALS`).
      {:error, :folder_unavailable} -> {:error, "failed"}
      {:error, _} -> {:error, "failed"}
    end
  end

  defp path_of(user, vault, id) do
    case Repo.with_tenant!(user.id, fn -> Rows.path_by_id(user, vault.id, id) end) do
      {:ok, path} -> {:ok, path}
      {:error, :not_found} -> {:error, "not_found"}
    end
  end

  defp target(user, vault, parent, name) do
    with {:ok, parent_path} <- if(parent, do: path_of(user, vault, parent), else: {:ok, ""}) do
      # A name the sanitizer changes away from one segment (".." stripped to
      # nothing) is refused rather than silently placed elsewhere.
      case PathSanitizer.sanitize_target(Path.join(parent_path, name)) do
        {:ok, path} when path != "" and path != parent_path -> {:ok, path}
        _ -> {:error, "invalid_name"}
      end
    end
  end

  defp cast_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, "bad_frame"}
    end
  end

  defp cast_id(_), do: {:error, "bad_frame"}

  defp cast_parent(nil), do: {:ok, nil}
  defp cast_parent(id), do: cast_id(id)

  # One segment: a slash would place the folder somewhere the client did not name.
  defp cast_name(name) when is_binary(name) and name != "" do
    if String.contains?(name, ["/", "\\"]), do: {:error, "invalid_name"}, else: {:ok, name}
  end

  defp cast_name(_), do: {:error, "invalid_name"}

  @doc """
  Emits `folder_changed` and the nudge for each of `folders` (their new
  paths) and returns the vault's seq, read in the caller's transaction so it
  is the op's own while the vault seq lock is held. A folder with no live row
  emits nothing. nil (no read, no event) when the user's key cannot be read.
  """
  @spec changed(map(), map(), [String.t()], String.t() | nil) :: non_neg_integer() | nil
  def changed(user, vault, folders, device_id) do
    # A caller's user struct can predate its DEK (a first write provisions
    # it); without the key no row would be found and nothing emitted.
    case Crypto.ensure_user_dek(user) do
      {:ok, user} -> emit_changed(user, vault, folders, device_id)
      _ -> nil
    end
  end

  defp emit_changed(user, vault, folders, device_id) do
    folders = Enum.uniq(folders)
    parents = Map.new(folders, &{&1, Rows.parent_path(&1)})

    Repo.with_tenant!(user.id, fn ->
      case Rows.find_ids(user, vault.id, Enum.uniq(folders ++ Map.values(parents))) do
        {:ok, ids} -> emit_found(user, vault, folders, parents, ids, device_id)
        {:error, _reason} -> nil
      end
    end)
  end

  defp emit_found(user, vault, folders, parents, ids, device_id) do
    seq = Vaults.raw_current_seq(vault.id)
    topic = "sync:#{user.id}:#{vault.id}"

    for {f, id} <- Enum.map(folders, &{&1, ids[&1]}), id != nil do
      Broadcast.emit(topic, "folder_changed", %{
        folder_id: id,
        parent_id: ids[parents[f]],
        name: f |> String.split("/") |> List.last(),
        seq: seq,
        deleted: false,
        device_id: device_id
      })

      Broadcast.emit(topic, "note_changed", %{
        event_type: "upsert",
        kind: "note",
        path: nudge_path(f)
      })
    end

    seq
  end

  @doc """
  The manifest's folder rows, read in the manifest's tenant transaction
  (`Rows.live_rows/2`). Cost: one
  O(folders) read here, then O(folders) name decrypts plus an O(notes) map
  lookup in `manifest/3`, next to the manifest's O(notes) path decrypts.
  """
  @spec manifest_rows(map()) :: [map()]
  def manifest_rows(vault), do: Rows.live_rows(vault.user_id, vault.id)

  @doc """
  Adds the folder list and each note's `folder_id` and `name` to a rendered
  manifest (`Location.place/3`), given `manifest_rows/1`'s result (nil: the
  body unchanged). A note's folder is
  found by the path it is served at, not `notes.folder_ref_id`, so the
  manifest keeps its index-only notes read; a note whose folder has no row
  yet (drift) gets `folder_id: nil` and is placed by its path.
  """
  @spec manifest(map(), [map()] | nil, binary()) :: map()
  def manifest(body, nil, _dek), do: body

  def manifest(%{notes: notes} = body, rows, dek) do
    {notes, folders} = Location.place(notes, rows, dek)
    Map.merge(body, %{notes: notes, folders: folders})
  end

  @doc """
  The `crdt_create` reply's extra fields: the note's `folder_id` (nil at
  root) and its folder chain (`chain/3`). A note `put_create_reply/3`
  filled answers from it with no read.
  """
  @spec create_reply(map(), map(), map()) :: map()
  def create_reply(_user, _vault, %{wire_folders: %{} = reply}), do: reply

  def create_reply(user, vault, note) do
    folder = if is_binary(note.path), do: Rows.parent_path(note.path), else: ""

    %{
      folder_id: Rows.public_ref(Map.get(note, :folder_ref_id), vault.id),
      folders: chain(user, vault, folder)
    }
  end

  @doc """
  `note` with its `create_reply/3` fields (`wire_folders`). Called inside
  the create's row transaction (`Notes.genesis_crdt_note/5` `:in_txn`), so
  the chain read joins it: one statement, no tenant transaction of its own.
  """
  @spec put_create_reply(map(), map(), Engram.Notes.Note.t()) :: Engram.Notes.Note.t()
  def put_create_reply(user, vault, note),
    do: %{note | wire_folders: create_reply(user, vault, note)}

  @doc "`POST /folders`'s extra fields: the created folder's chain (`chain/3`)."
  @spec created_reply(map(), map(), String.t()) :: map()
  def created_reply(user, vault, folder), do: %{folders: chain(user, vault, folder)}

  # `[%{id, parent_id, name}]` for `folder` and every ancestor, root first
  # (root itself has no entry, so its children have parent_id nil), so a
  # client learns a new nested folder's ids at once. ONE bounded read: the
  # folder's parent chain walked from the root (`Rows.ids_by_path/3`, one
  # probe per prefix); names are the path's own segments, so nothing is decrypted. The
  # chain stops at the first prefix with no row (a writer creates ancestors
  # first, so that is only drift). Empty when the key does not load: the
  # folder exists by now, and the client reads the chain at its next sync.
  defp chain(_user, _vault, ""), do: []

  defp chain(user, vault, folder) do
    prefixes = Rows.prefixes(folder)

    case Repo.with_tenant!(user.id, fn -> Rows.find_ids(user, vault.id, prefixes) end) do
      {:ok, ids} -> chain_entries(prefixes, ids)
      {:error, _reason} -> []
    end
  end

  defp chain_entries(prefixes, ids) do
    prefixes
    |> Enum.reduce_while({[], nil}, fn prefix, {acc, parent} ->
      case ids[prefix] do
        nil ->
          {:halt, {acc, parent}}

        id ->
          name = prefix |> String.split("/") |> List.last()
          {:cont, {[%{id: id, parent_id: parent, name: name} | acc], id}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # A trailing slash keeps a folder named like a note off the plugin's CRDT
  # branch (`isCrdtEligiblePath` matches the extension).
  defp nudge_path(path) do
    if PathSanitizer.note_file?(path), do: path <> "/", else: path
  end

  # op_id is client-supplied: logged only when it is a short string.
  defp log(vault, payload, reply) do
    op_id = payload["op_id"]

    Logger.info(
      "folder_op",
      Metadata.with_category(:info, :sync,
        vault_id: vault.id,
        event_type: if(is_binary(payload["op"]), do: String.slice(payload["op"], 0, 16)),
        event_id: if(is_binary(op_id) and byte_size(op_id) <= 64, do: op_id),
        result:
          case reply do
            {:ok, _} -> "ok"
            {:error, reason} -> reason
          end
      )
      # Forensic: one line per folder op, and the record of who moved what.
      |> Metadata.ship_to_loki()
    )
  end
end
