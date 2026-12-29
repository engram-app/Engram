defmodule EngramWeb.TrashController do
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  action_fallback EngramWeb.FallbackController

  alias Engram.{Folders, Pager}
  alias Engram.Trash.{Erase, Items}
  alias EngramWeb.LimitResponse
  alias EngramWeb.Schemas

  # Why a restore is refused while the item stays in the trash.
  @conflicts [:path_taken, :note_path, :conflict, :changed]

  @item [
    kind: [
      in: :path,
      schema: %OpenApiSpex.Schema{type: :string, enum: ["note", "attachment"]},
      required: true,
      description: "The item's `kind`"
    ],
    id: [in: :path, type: :string, required: true, description: "The item's `id`"]
  ]

  operation(:index,
    operation_id: "trash",
    summary: "List deleted notes and attachments",
    description:
      "The notes and attachments deleted from the current vault that can still be restored, " <>
        "newest deletion first, each with the moment it stops being restorable.",
    tags: ["Trash"],
    parameters: Schemas.Paging.parameters(Items.page_default()),
    responses: [
      ok: {"Trash", "application/json", Schemas.TrashResponse},
      bad_request: {"Invalid cursor", "application/json", Schemas.MessageError},
      service_unavailable: Schemas.MessageError.key_unavailable()
    ]
  )

  def index(conn, params) do
    opts = Pager.opts(params, Items.page_default())

    case Items.list(conn.assigns.current_user, conn.assigns.current_vault, opts) do
      {:ok, page} -> json(conn, page)
      {:error, :invalid_cursor} -> error(conn, 400, :invalid_cursor)
      {:error, _reason} = err -> err
    end
  end

  operation(:restore,
    operation_id: "trash-restore",
    summary: "Restore a deleted note or attachment",
    description:
      "Puts one deleted item back where it was, recreating its folder when that is gone. " <>
        "Nothing is overwritten: 409 `path_taken` when something else now has its path.",
    tags: ["Trash"],
    parameters: @item,
    responses: [
      ok: {"Restored", "application/json", Schemas.TrashRestoreResponse},
      payment_required: {"Plan limit reached", "application/json", Schemas.LimitError},
      not_found: {"No such deleted item", "application/json", Schemas.MessageError},
      conflict:
        {"`path_taken`, `note_path`, `conflict` or `changed`: the item stays in the trash",
         "application/json", Schemas.MessageError},
      gone:
        {"`expired` or `unavailable`: it can no longer be restored", "application/json",
         Schemas.MessageError},
      unprocessable_entity:
        {"`unreadable`: the item is damaged", "application/json", Schemas.MessageError},
      service_unavailable: Schemas.MessageError.key_unavailable()
    ]
  )

  def restore(conn, %{"kind" => kind, "id" => id}) do
    with {:ok, kind} <- kind(kind),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, path} <-
           Folders.restore_item(conn.assigns.current_user, conn.assigns.current_vault, kind, id) do
      json(conn, %{path: path})
    else
      :error -> error(conn, 404, :not_found)
      {:error, {:limit_reached, key, limit, now}} -> past_cap(conn, key, limit, now)
      {:error, :not_found} -> error(conn, 404, :not_found)
      {:error, reason} when reason in [:expired, :unavailable] -> error(conn, 410, reason)
      {:error, :unreadable} -> error(conn, 422, :unreadable)
      {:error, reason} when reason in @conflicts -> error(conn, 409, reason)
      {:error, _reason} = err -> err
    end
  end

  operation(:delete,
    operation_id: "trash-delete-forever",
    summary: "Erase a deleted note or attachment for good",
    description:
      "Erases one item that is in the trash: its content, older versions, search data and " <>
        "stored file. It cannot be restored afterwards. Backups hold it for up to 90 days. " <>
        "Web app sessions only.",
    tags: ["Trash"],
    parameters: @item,
    responses: [
      no_content: "Erased",
      forbidden: {"Not a web app session", "application/json", Schemas.MessageError},
      not_found: {"No such deleted item", "application/json", Schemas.MessageError},
      service_unavailable:
        {"`not_erased`: the item is still in the trash, try again", "application/json",
         Schemas.MessageError}
    ]
  )

  def delete(conn, %{"kind" => kind, "id" => id}) do
    with {:ok, kind} <- kind(kind),
         {:ok, id} <- Ecto.UUID.cast(id),
         :ok <- Erase.item(conn.assigns.current_user, conn.assigns.current_vault, kind, id) do
      send_resp(conn, 204, "")
    else
      :error -> error(conn, 404, :not_found)
      {:error, :not_found} -> error(conn, 404, :not_found)
      {:error, :not_erased} -> error(conn, 503, :not_erased)
    end
  end

  operation(:empty,
    operation_id: "trash-empty",
    summary: "Erase everything in the trash for good",
    description:
      "Starts erasing every item deleted from the current vault before this moment, as " <>
        "`trash-delete-forever` does for one. It runs in the background: `emptying` of the " <>
        "trash list is true until it ends. Web app sessions only.",
    tags: ["Trash"],
    responses: [
      accepted: {"Started", "application/json", Schemas.TrashEmptyResponse},
      forbidden: {"Not a web app session", "application/json", Schemas.MessageError}
    ]
  )

  def empty(conn, _params) do
    with {:ok, before} <-
           Erase.request_empty(conn.assigns.current_user, conn.assigns.current_vault) do
      conn |> put_status(202) |> json(%{before: before})
    end
  end

  defp kind("note"), do: {:ok, :note}
  defp kind("attachment"), do: {:ok, :attachment}
  defp kind(_), do: :error

  defp past_cap(conn, :notes_cap, limit, current),
    do: LimitResponse.halt(conn, "notes_cap_exceeded", :notes_cap, limit, current)

  defp past_cap(conn, :attachment_bytes_cap, limit, current),
    do:
      LimitResponse.halt(
        conn,
        "attachments_quota_exceeded",
        :attachment_bytes_cap,
        limit,
        current
      )

  defp error(conn, status, reason),
    do: conn |> put_status(status) |> json(%{error: to_string(reason)})
end
