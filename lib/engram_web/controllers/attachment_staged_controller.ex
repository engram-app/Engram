defmodule EngramWeb.AttachmentStagedController do
  @moduledoc """
  Staged (MCP) direct uploads over `Engram.Attachments.Direct` (spec
  `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md` section 4): an
  agent PUTs plaintext parts straight to the private staging bucket with
  presigned URLs, then completes; the server seals the file to format v3 in
  a background job. Thin: refusals map to agent-facing codes
  (`staged_unavailable` with the parts protocol to use instead,
  `use_single_request`). Same credentials as the parts protocol (the MCP
  token surface), and every route is a write.

  Every response is `Cache-Control: no-store`: success bodies carry
  presigned URLs.
  """
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias Engram.Attachments.Direct
  alias EngramWeb.AttachmentRefusal
  alias EngramWeb.AttachmentRefusalTelemetry
  alias EngramWeb.AttachmentsController
  alias EngramWeb.Schemas

  action_fallback EngramWeb.FallbackController

  plug :no_store
  plug AttachmentRefusalTelemetry when action in [:start, :part_urls, :complete]

  @id_param [in: :path, type: :string, required: true, description: "Upload id"]

  @unavailable {"`staged_unavailable` (`reason`: `disabled`, `busy`, `budget`, `too_large`): " <>
                  "use the parts protocol named in `use`; or `upload_id_conflict`",
                "application/json", Schemas.MessageError}

  operation(:start,
    operation_id: "attachment-staged-start",
    summary: "Start a staged upload straight to storage",
    description:
      "For one file of any size from 1 byte: opens a multipart upload in the private " <>
        "staging bucket and presigns one UploadPart URL per SHA-256 in `part_sha256` (8 MiB " <>
        "plaintext parts, at most 32 per call), each pinned to the part's length and SHA-256. " <>
        "400 `use_single_request` for an empty file, which takes the single raw POST. 409 " <>
        "`staged_unavailable` when staged uploads are off, the seal lane is busy, the hourly " <>
        "budget is spent or the file is over 20 GiB: use the parts protocol. URLs live 10 " <>
        "minutes; a session stays open 12 hours. At most 50 sessions of files up to 11 MB " <>
        "and 4 of larger ones may be open at once (429 `too_many_uploads`: retry shortly). " <>
        "503 `sealing_busy`: files up to 11 MB are not being saved right now; nothing was " <>
        "stored, retry the same start after `Retry-After` seconds.",
    tags: ["Attachments"],
    request_body:
      {"File", "application/json", Schemas.AttachmentStagedStartRequest, required: true},
    responses: [
      created: {"Session opened", "application/json", Schemas.AttachmentStagedSession},
      ok:
        {"A retried start of a session past complete (its status) or committed (the attachment)",
         "application/json", Schemas.AttachmentStagedStatus},
      bad_request: {"`use_single_request`", "application/json", Schemas.MessageError},
      payment_required: {"Plan, size or quota", "application/json", Schemas.LimitError},
      conflict: @unavailable,
      unprocessable_entity:
        {"`invalid_request`, `invalid_path`, `invalid_mime_type`, or `note_path`: `.md` and " <>
           "`.canvas` files are notes, not attachments", "application/json", Schemas.Error},
      too_many_requests: {"`too_many_uploads`", "application/json", Schemas.Error},
      service_unavailable:
        {"`rotation_in_progress` or `sealing_busy`", "application/json", Schemas.MessageError},
      bad_gateway: {"Storage backend failure", "application/json", Schemas.MessageError}
    ]
  )

  def start(conn, params) do
    user = conn.assigns.current_user
    item = Map.take(params, ~w(path size_bytes mtime mime_type client_upload_id part_sha256))

    # The plan gates (attachments on the plan, text-only) run in
    # `Direct.start/4`, derived from `user` (`Attachments.plan_gate/2`).
    case Direct.start(user, conn.assigns.current_vault, [item], seal: :server) do
      {:ok, [result]} -> start_answer(conn, result)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp start_answer(conn, {:ok, session}) do
    conn
    |> put_status(201)
    |> json(Map.take(session, [:upload_id, :part_size, :part_count, :expires_at, :urls]))
  end

  defp start_answer(conn, {:committed, att}),
    do: json(conn, %{attachment: AttachmentsController.serialize_metadata(att)})

  defp start_answer(conn, {:staged, status}), do: json(conn, status)
  defp start_answer(conn, {:error, reason}), do: refuse(conn, reason)

  operation(:part_urls,
    operation_id: "attachment-staged-part-urls",
    summary: "Presign more parts of a staged upload",
    description:
      "Presigns the listed parts (at most 32 per call) of an open staged session. 409 " <>
        "`upload_not_open` once completed, 409 `upload_too_old` past 12 hours.",
    tags: ["Attachments"],
    parameters: [id: @id_param],
    request_body:
      {"Parts", "application/json", Schemas.AttachmentStagedPartUrlsRequest, required: true},
    responses: [
      ok: {"Part URLs", "application/json", Schemas.AttachmentStagedSession},
      not_found: {"No such staged session", "application/json", Schemas.MessageError},
      conflict: {"Not open, or too old", "application/json", Schemas.MessageError},
      request_entity_too_large: {"`batch_too_large`", "application/json", Schemas.MessageError}
    ]
  )

  def part_urls(conn, %{"id" => id} = params) do
    case Direct.part_urls(
           conn.assigns.current_user,
           conn.assigns.current_vault,
           id,
           params["parts"],
           kind: :staged
         ) do
      {:ok, session} ->
        json(conn, Map.take(session, [:upload_id, :part_size, :part_count, :expires_at, :urls]))

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  operation(:complete,
    operation_id: "attachment-staged-complete",
    summary: "Complete a staged upload",
    description:
      "Checks what storage holds (409 `missing_parts` lists what to PUT), then answers 202 " <>
        "`sealing`: the server seals the file in the background; poll " <>
        "`GET /api/attachment-uploads/{id}` until `committed`. 200 with the attachment when " <>
        "the live file already holds these bytes. A retried complete answers the current " <>
        "status and does nothing else.",
    tags: ["Attachments"],
    parameters: [id: @id_param],
    responses: [
      accepted: {"Sealing", "application/json", Schemas.AttachmentStagedStatus},
      ok: {"Already live, or the current status", "application/json", Schemas.AttachmentResponse},
      not_found: {"No such staged session", "application/json", Schemas.Error},
      conflict: {"`missing_parts` or `upload_too_old`", "application/json", Schemas.Error},
      payment_required: {"Quota exceeded", "application/json", Schemas.LimitError},
      service_unavailable: {"`rotation_in_progress`", "application/json", Schemas.MessageError},
      bad_gateway: {"Storage backend failure", "application/json", Schemas.MessageError}
    ]
  )

  def complete(conn, %{"id" => id}) do
    case Direct.complete_staged(conn.assigns.current_user, conn.assigns.current_vault, id) do
      {:ok, {:sealing, status}} ->
        conn
        |> put_status(202)
        |> put_resp_header("retry-after", "5")
        |> json(status)

      {:ok, {:committed, att}} ->
        json(conn, %{attachment: AttachmentsController.serialize_metadata(att)})

      {:ok, {:staged, status}} ->
        json(conn, status)

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  # The admission refusals, as an agent can act on them (spec section 7).
  defp refuse(conn, :via_server), do: refuse(conn, {:staged_unavailable, :disabled})

  defp refuse(conn, {:format_unsupported, :flag}),
    do: refuse(conn, {:staged_unavailable, :disabled})

  defp refuse(conn, {:format_unsupported, :backpressure}),
    do: refuse(conn, {:staged_unavailable, :busy})

  defp refuse(conn, {:format_unsupported, :budget}),
    do: refuse(conn, {:staged_unavailable, :budget})

  defp refuse(conn, reason), do: AttachmentRefusal.send_refusal(conn, reason)

  defp no_store(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")
end
