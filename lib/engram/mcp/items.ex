defmodule Engram.MCP.Items do
  @moduledoc """
  `move_item` and `delete_item`: one tool each for notes, attachments and
  folders, up to 20 per call.

  There is no second move or delete here. Each item is resolved to a kind and
  handed to the single-kind handler (`Engram.MCP.Handlers`), so its checks,
  broadcasts and error codes are the ones the retired per-kind tools have.
  Items run in order and each reports its own result: a batch where some
  succeed is a success whose payload names the failures.
  """

  alias Engram.{Attachments, Notes, Repo}
  alias Engram.Crypto.DekUnavailableError
  alias Engram.Folders.Rows
  alias Engram.Logger.Metadata
  alias Engram.MCP.{Handlers, ToolError}
  alias Engram.Notes.PathSanitizer
  alias Engram.Vaults.SeqGate

  require Logger

  @max_items 20

  @doc "Most items one call takes."
  @spec max_items() :: 20
  def max_items, do: @max_items

  @spec move(map(), map(), map()) :: {:ok, String.t(), map()} | {:error, ToolError.t()}
  def move(user, vault, args) do
    with {:ok, paths} <- batch(args["paths"]),
         {:ok, to} <- destination(paths, args["to"]) do
      paths |> each(&%{"from" => &1, "to" => to}, &move_one(user, vault, &1, to)) |> reply(%{})
    end
  end

  # As `mv`: into `to` when it ends in "/", else `to` is the one item's new
  # path. Several items cannot share one path, so that is refused, not guessed.
  defp destination(_paths, to) when not is_binary(to) or to == "",
    do: ToolError.error(:invalid_arguments, "to is required; \"/\" is the vault root")

  defp destination([_, _ | _], to) do
    if String.ends_with?(to, "/"),
      do: {:ok, to},
      else:
        ToolError.error(
          :invalid_arguments,
          "to must be a folder ending in / when moving several paths, e.g. \"#{to}/\""
        )
  end

  defp destination(_paths, to), do: {:ok, to}

  @spec delete(map(), map(), map()) :: {:ok, String.t(), map()} | {:error, ToolError.t()}
  def delete(user, vault, args) do
    with {:ok, paths} <- batch(args["paths"]) do
      # One op for the whole call, so one restore_deleted undoes all of it.
      op = Ecto.UUID.generate()
      recursive = args["recursive"] == true
      results = each(paths, &%{"path" => &1}, &delete_one(user, vault, &1, recursive, op))

      undo =
        Enum.find_value(results, %{"delete_op_id" => nil, "restorable_until" => nil}, fn
          {:ok, _text, _item, %{"delete_op_id" => ^op} = undo} -> undo
          _ -> nil
        end)

      reply(results, undo)
    end
  end

  @doc false
  def batch([_ | _] = items) when length(items) <= @max_items, do: {:ok, items}

  def batch(_items),
    do: ToolError.error(:invalid_arguments, "paths must hold 1 to #{@max_items} entries")

  @doc """
  Runs `fun` on each path, as `move_item` does: each commits on its own, and a
  crash after one landed keeps the reply. `fun` gives `{:ok, text, item}` or a
  tool error.
  """
  @spec each_path([String.t()], (String.t() -> term())) ::
          {:ok, String.t(), map()} | {:error, ToolError.t()}
  def each_path(paths, fun) do
    paths
    |> each(&%{"path" => &1}, fn path ->
      case fun.(path) do
        {:ok, text, item} -> {:ok, text, Map.put(item, "ok", true), %{}}
        {:error, error} -> failed(error, %{"path" => path})
      end
    end)
    |> reply(%{})
  end

  # Runs `fun` on each path in order. Each item commits on its own, so a crash
  # or a shed write after one landed must not lose the reply: it holds the undo
  # id. The rest is not tried. Before anything landed the crash is the call's
  # own, answered by the controller like any tool's.
  defp each(paths, item, fun) do
    {results, _state} = Enum.map_reduce(paths, :none_landed, &step(&1, &2, item, fun))
    results
  end

  defp step(path, {:stopped, code} = state, item, _fun) do
    message = "Not tried, because an earlier path stopped the call: #{path}"
    {failed({code, message}, item.(path)), state}
  end

  defp step(path, state, item, fun) do
    case guarded(fun, path, state) do
      {:stopped, error} -> {failed(error, item.(path)), {:stopped, elem(error, 0)}}
      # Failed, but part of it may have landed: a later crash must not lose it.
      {:partial, failure} -> {failure, :landed}
      {:ok, _text, _item, _undo} = done -> {done, :landed}
      failure -> {failure, state}
    end
  end

  defp guarded(fun, path, :none_landed), do: fun.(path)

  defp guarded(fun, path, :landed) do
    fun.(path)
  catch
    kind, reason -> stopped(kind, reason, path)
  end

  # The same split as the controller's `run_tool_handler/4`: load is a warning
  # and clears on its own, a statement past its bound is one too but would time
  # out again, anything else is an error.
  defp stopped(kind, reason, path) do
    partly = "Stopped at #{path}. Part of it may be applied; check it"

    {level, error} =
      case reason do
        %DekUnavailableError{plug_status: 503} ->
          {:warning, ToolError.busy(partly)}

        %SeqGate.BusyError{} ->
          {:warning, ToolError.busy(partly)}

        %Engram.Crypto.RotationInProgressError{} ->
          {:warning, ToolError.busy(partly)}

        %Engram.Repo.ShedError{code: :lock_not_available} ->
          {:warning, ToolError.busy(partly)}

        %Engram.Repo.ShedError{} ->
          {:warning,
           {:tool_error, partly <> ". It took too long on the server; narrow it before retrying."}}

        _ ->
          {:error, {:tool_error, partly <> ", then retry it."}}
      end

    Logger.log(
      level,
      "mcp batch stopped partway",
      Metadata.with_category(level, :http,
        kind: kind,
        reason_label: Engram.Telemetry.error_kind(reason)
      )
    )

    {:stopped, error}
  end

  defp move_one(user, vault, from, to) do
    kind = kind(user, vault, from)

    case refuse_folder_name(user, vault, kind, from, to) do
      :ok -> move_as(kind, user, vault, from, to)
      {:error, error} -> failed(error, %{"from" => from, "to" => to, "kind" => kind})
    end
  end

  # "Archive" for a note most likely means the folder. Taken as the new path
  # it drops the .md, and devices stop seeing a note.
  defp refuse_folder_name(user, vault, kind, from, to) do
    if kind != "folder" and not String.ends_with?(to, "/") and
         (not PathSanitizer.keeps_extension?(from, to) or
            folder?(user, vault, to)),
       do:
         ToolError.error(
           :invalid_arguments,
           "to must end in / to move into a folder (\"#{to}/\"), or be the full new path " <>
             "with its extension"
         ),
       else: :ok
  end

  defp move_as(kind, user, vault, from, to) do
    {tool, old_key, new_key} = move_call(kind)
    args = %{old_key => bare(from), new_key => target(from, to)}

    case Handlers.handle(tool, user, vault, args) do
      {:ok, text, payload} ->
        item =
          payload
          |> Map.take(["notes", "attachments"])
          |> Map.merge(%{"from" => from, "to" => payload[new_key], "kind" => kind, "ok" => true})

        {:ok, text, item, %{}}

      {:error, error} ->
        failed(error, %{"from" => from, "to" => to, "kind" => kind})
    end
  end

  defp move_call("note"), do: {"rename_note", "old_path", "new_path"}
  defp move_call("attachment"), do: {"move_attachment", "old_path", "new_path"}
  defp move_call("folder"), do: {"rename_folder", "old_folder", "new_folder"}

  defp target(from, to) do
    path = String.trim_leading(to, "/")
    if String.ends_with?(to, "/"), do: path <> Path.basename(from), else: path
  end

  defp delete_one(user, vault, path, recursive, op) do
    kind = kind(user, vault, path)
    there? = kind != "folder" or folder?(user, vault, path)
    key = if kind == "folder", do: "folder", else: "path"
    # The atom key cannot come from a client: JSON arguments have string keys.
    args = %{key => bare(path), "recursive" => recursive, op_id: op}

    # A folder's contents go in chunks that commit on their own, so one that
    # fails partway has deleted some, under an op id only this reply can tell.
    partial? = kind == "folder" and recursive and bare(path) != ""

    case delete_as(kind, user, vault, args, path, partial?) do
      {:stopped, error} ->
        {:stopped, with_undo(error, op)}

      # delete_folder answers "deleted" for a folder that was never there.
      {:ok, _text, %{"notes" => 0, "attachments" => 0}} when not there? ->
        item = %{"path" => path, "kind" => kind, "ok" => true, "deleted" => false}
        {:ok, "Nothing at: #{path}", item, %{}}

      {:ok, text, payload} ->
        item =
          payload
          |> Map.take(["notes", "attachments"])
          |> Map.merge(%{
            "path" => path,
            "kind" => kind,
            "ok" => true,
            "deleted" => Map.get(payload, "deleted", true)
          })

        undo = Map.take(payload, ["delete_op_id", "restorable_until"])
        {:ok, delete_text(text, undo), item, undo}

      {:error, error} ->
        item = %{"path" => path, "kind" => kind}

        if partial?,
          do: {:partial, failed(with_undo(error, op), item)},
          else: failed(error, item)
    end
  end

  defp delete_as(kind, user, vault, args, _path, false),
    do: Handlers.handle("delete_#{kind}", user, vault, args)

  defp delete_as(kind, user, vault, args, path, true) do
    delete_as(kind, user, vault, args, path, false)
  catch
    kind, reason -> stopped(kind, reason, path)
  end

  defp with_undo(error, op) do
    with_message(
      error,
      String.trim_trailing(ToolError.message(error), ".") <>
        ". If part of it was deleted, restore_deleted with op_id #{op} brings that back."
    )
  end

  # What a path names: a live note or attachment first, then a folder. A
  # trailing "/" always means the folder. With nothing there, a path with an
  # extension is a missing file, so the reply says "note not found" and not
  # "folder not found"; "1. Projects" has one too, so the folder is looked up.
  defp kind(user, vault, path) do
    name = bare(path)

    cond do
      String.ends_with?(path, "/") -> "folder"
      Notes.note_exists?(user, vault, name) -> "note"
      attachment?(user, vault, name) -> "attachment"
      Path.extname(name) == "" or folder?(user, vault, name) -> "folder"
      true -> "note"
    end
  end

  # A key that does not load raises, like the note and folder checks around it:
  # "no such file" would send the call on to delete or move something else.
  defp attachment?(user, vault, path) do
    case Attachments.get_attachment_meta(user, vault, path) do
      {:ok, %{}} -> true
      {:ok, nil} -> false
      {:error, :decrypt_failed} -> false
      {:error, reason} -> raise DekUnavailableError, reason
    end
  end

  defp folder?(user, vault, path) do
    Repo.with_tenant!(user.id, fn -> Rows.ids_at(user, vault.id, [bare(path)]) end) != []
  end

  # A leading "/" is the vault root, as on every MCP path.
  defp bare(path), do: String.trim(path, "/")

  defp failed(error, item) do
    message = ToolError.message(error)
    code = error |> ToolError.result() |> ToolError.result_code()
    item = Map.merge(item, %{"ok" => false, "error" => message, "error_code" => code})
    {:error, error, item}
  end

  # Every item failed: the call failed, under the first item's code.
  defp reply(results, extra) do
    text = Enum.map_join(results, "\n", &line/1)

    if Enum.any?(results, &match?({:ok, _, _, _}, &1)) do
      items = Enum.map(results, &elem(&1, 2))
      {:ok, text <> undo_line(extra), Map.put(extra, "results", items)}
    else
      [{:error, first, _} | _] = results
      {:error, with_message(first, text)}
    end
  end

  defp line({:ok, text, _item, _undo}), do: text
  defp line({:error, error, _item}), do: "Failed: " <> ToolError.message(error)

  defp with_message({code, _message}, text), do: {code, text}
  defp with_message({code, _message, meta}, text), do: {code, text, meta}
  defp with_message(_message, text), do: text

  defp undo_line(%{"delete_op_id" => op, "restorable_until" => until}) when is_binary(op),
    do: "\nIn trash until #{until}. Undo: restore_deleted with op_id #{op}."

  defp undo_line(_extra), do: ""

  # The per-item undo line is dropped (`reply/2` prints one for the call); the
  # line that says an item cannot be restored is kept.
  defp delete_text(text, %{"delete_op_id" => op}) when is_binary(op),
    do: text |> String.split("\n", parts: 2) |> hd()

  defp delete_text(text, _undo), do: text
end
