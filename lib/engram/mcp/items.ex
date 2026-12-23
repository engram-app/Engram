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

  alias Engram.{Attachments, Notes}
  alias Engram.MCP.{Handlers, ToolError}

  @max_items 20

  @doc "Most items one call takes."
  @spec max_items() :: pos_integer()
  def max_items, do: @max_items

  @spec move(map(), map(), map()) :: {:ok, String.t(), map()} | {:error, ToolError.t()}
  def move(user, vault, args) do
    with {:ok, paths} <- batch(args["paths"]),
         {:ok, to} <- destination(paths, args["to"]) do
      paths |> Enum.map(&move_one(user, vault, &1, to)) |> reply(%{})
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
      results = Enum.map(paths, &delete_one(user, vault, &1, recursive, op))

      undo =
        Enum.find_value(results, %{"delete_op_id" => nil, "restorable_until" => nil}, fn
          {:ok, _text, _item, %{"delete_op_id" => ^op} = undo} -> undo
          _ -> nil
        end)

      reply(results, undo)
    end
  end

  defp batch([_ | _] = items) when length(items) <= @max_items, do: {:ok, items}

  defp batch(_items),
    do: ToolError.error(:invalid_arguments, "paths must hold 1 to #{@max_items} entries")

  defp move_one(user, vault, from, to) do
    kind = kind(user, vault, from)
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
    if String.ends_with?(to, "/"),
      do: String.trim_leading(to, "/") <> Path.basename(from),
      else: to
  end

  defp delete_one(user, vault, path, recursive, op) do
    kind = kind(user, vault, path)
    key = if kind == "folder", do: "folder", else: "path"
    # The atom key cannot come from a client: JSON arguments have string keys.
    args = %{key => bare(path), "recursive" => recursive, op_id: op}

    case Handlers.handle("delete_#{kind}", user, vault, args) do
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
        failed(error, %{"path" => path, "kind" => kind})
    end
  end

  # What a path names: a live note or attachment first, then a folder. A
  # trailing "/" always means the folder. With nothing there, a path with an
  # extension is a missing file, so the reply says "note not found" and not
  # "folder not found".
  defp kind(user, vault, path) do
    cond do
      String.ends_with?(path, "/") -> "folder"
      Notes.note_exists?(user, vault, path) -> "note"
      match?({:ok, %{}}, Attachments.get_attachment_meta(user, vault, path)) -> "attachment"
      Path.extname(path) != "" -> "note"
      true -> "folder"
    end
  end

  defp bare(path), do: String.trim_trailing(path, "/")

  defp failed(error, item) do
    message = ToolError.message(error)
    code = ToolError.result(error)["_meta"]["engram.page/error_code"]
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
