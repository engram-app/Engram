defmodule EngramWeb.AccountExportsController do
  @moduledoc """
  The signed-in user's account exports (`Engram.Accounts.Export`). Session only
  (router). With the export switched off `index` says so and everything else
  is a 404.
  """

  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias Engram.Accounts.Export
  alias Engram.Vaults
  alias EngramWeb.AttachmentRawResponse
  alias EngramWeb.Schemas

  action_fallback EngramWeb.FallbackController

  plug :require_enabled when action != :index

  @part_params [
    id: [in: :path, type: :string, description: "Export id", required: true],
    part: [in: :path, type: :integer, description: "Archive number", required: true]
  ]

  operation(:index,
    operation_id: "account-exports-list",
    summary: "List account exports",
    description: "The newest exports, and whether a new one can be requested now.",
    "x-internal": true,
    tags: ["Account"],
    responses: [ok: {"Exports", "application/json", Schemas.AccountExportsResponse}]
  )

  def index(conn, _params) do
    if Export.enabled?(),
      do: json(conn, overview_json(conn.assigns.current_user)),
      else: json(conn, %{enabled: false, exports: [], blocked: nil, retry_at: nil})
  end

  operation(:create,
    operation_id: "account-exports-create",
    summary: "Request an account export",
    description:
      "Queues one zip per vault with every note and file. An email is sent when it is ready.",
    "x-internal": true,
    tags: ["Account"],
    responses: [
      accepted: {"Requested", "application/json", Schemas.AccountExportsResponse},
      forbidden: {"lifetime_exceeded", "application/json", Schemas.MessageError},
      not_found: {"Exports are switched off", "application/json", Schemas.MessageError},
      conflict: {"already_running", "application/json", Schemas.MessageError},
      unprocessable_entity: {"too_large", "application/json", Schemas.MessageError},
      too_many_requests: {"rate_exceeded", "application/json", Schemas.MessageError}
    ]
  )

  def create(conn, _params) do
    user = conn.assigns.current_user

    case Export.request(user) do
      {:ok, _export} -> conn |> put_status(202) |> json(overview_json(user))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  operation(:download,
    operation_id: "account-exports-download",
    summary: "Start a download",
    description:
      "Returns a link that works for a few minutes, or a null `url` where storage cannot be " <>
        "reached by the client: then fetch `file`.",
    "x-internal": true,
    tags: ["Account"],
    parameters: @part_params,
    responses: [
      ok: {"Download", "application/json", Schemas.AccountExportDownload},
      not_found: {"No such export or archive", "application/json", Schemas.MessageError},
      conflict: {"not_ready, or expired", "application/json", Schemas.MessageError}
    ]
  )

  def download(conn, %{"id" => id, "part" => part}) do
    case Export.download(conn.assigns.current_user, id, part_number(part)) do
      {:ok, {:url, url}} -> conn |> no_store() |> json(%{url: url})
      {:ok, :stream} -> json(conn, %{url: nil})
      {:error, reason} -> refuse(conn, reason)
    end
  end

  operation(:file,
    operation_id: "account-exports-file",
    summary: "Download an archive through the server",
    description: "The zip itself, for a server whose storage the client cannot reach.",
    "x-internal": true,
    tags: ["Account"],
    parameters: @part_params,
    responses: [
      ok: {"Zip", "application/zip", %OpenApiSpex.Schema{type: :string, format: :binary}},
      not_found: {"No such export or archive", "application/json", Schemas.MessageError},
      conflict: {"not_ready, or expired", "application/json", Schemas.MessageError}
    ]
  )

  def file(conn, %{"id" => id, "part" => part}) do
    case Export.open_stream(conn.assigns.current_user, id, part_number(part)) do
      {:ok, %{stream: stream, filename: filename}} ->
        conn
        |> no_store()
        |> put_resp_content_type("application/zip", nil)
        |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
        |> AttachmentRawResponse.send_stream(200, stream)

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  defp require_enabled(conn, _opts) do
    if Export.enabled?(), do: conn, else: conn |> refuse(:disabled) |> halt()
  end

  defp refuse(conn, reason) do
    status =
      case reason do
        :lifetime_exceeded -> 403
        gone when gone in [:disabled, :not_found, :no_such_part] -> 404
        busy when busy in [:already_running, :not_ready] -> 409
        :too_large -> 422
        :rate_exceeded -> 429
      end

    error = if status == 404, do: :not_found, else: reason
    conn |> put_status(status) |> json(%{error: error})
  end

  defp no_store(conn), do: put_resp_header(conn, "cache-control", "private, no-store")

  # 0 is no archive's number.
  defp part_number(part) do
    case Integer.parse(part) do
      {n, ""} when n > 0 -> n
      _ -> 0
    end
  end

  defp overview_json(user) do
    %{exports: exports, blocked: blocked, retry_at: retry_at} = Export.overview(user)

    # Read now, never stored on the export: a vault's name is encrypted.
    names =
      if Enum.any?(exports, &Export.downloadable?/1),
        do: Map.new(Vaults.list_vaults(user), &{&1.id, &1.name}),
        else: %{}

    %{
      enabled: true,
      exports: Enum.map(exports, &export_json(&1, names)),
      blocked: blocked,
      retry_at: retry_at
    }
  end

  defp export_json(export, names) do
    downloadable? = Export.downloadable?(export)

    %{
      id: export.id,
      status: if(export.status == :ready and lapsed?(export), do: :expired, else: export.status),
      requested_at: export.inserted_at,
      expires_at: export.expires_at,
      size_bytes: export.size_bytes,
      error: Export.failure(export),
      archives:
        if(downloadable?, do: Enum.map(export.s3_keys, &archive_json(&1, names)), else: [])
    }
  end

  # Past its date but not swept yet (the sweep is hourly).
  defp lapsed?(%{expires_at: nil}), do: false
  defp lapsed?(%{expires_at: at}), do: not DateTime.after?(at, DateTime.utc_now())

  defp archive_json(entry, names) do
    %{
      part: entry["part"],
      vault_name: names[entry["vault_id"]],
      size_bytes: entry["size_bytes"],
      warnings: entry["warnings"] || 0
    }
  end
end
