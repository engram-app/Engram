defmodule EngramWeb.SecurityEventsController do
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias Engram.{Pager, SecurityEvents}
  alias EngramWeb.Schemas

  operation(:index,
    operation_id: "security-events",
    summary: "List recent changes in account access",
    description:
      "Apps connected, devices linked, API keys created or revoked, and connections ended on " <>
        "the caller's account in the last 90 days, newest first. Session only.",
    tags: ["Connections"],
    parameters: Schemas.Paging.parameters(SecurityEvents.page_default()),
    responses: [
      ok: {"Events", "application/json", Schemas.SecurityEventsResponse},
      bad_request: {"Invalid cursor", "application/json", Schemas.MessageError}
    ]
  )

  def index(conn, params) do
    opts = Pager.opts(params, SecurityEvents.page_default())

    case SecurityEvents.list(conn.assigns.current_user, opts) do
      {:ok, page} ->
        json(conn, page)

      {:error, :invalid_cursor} ->
        conn |> put_status(400) |> json(%{error: "invalid_cursor"})
    end
  end
end
