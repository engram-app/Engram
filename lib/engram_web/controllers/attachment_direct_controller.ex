defmodule EngramWeb.AttachmentDirectController do
  @moduledoc """
  Direct-to-S3 client-sealed attachment transfer over
  `Engram.Attachments.Direct` (Engram #2896, spec 2026-12-09 sections 5 and
  6): batch start, more part URLs, batch complete, and download targets.

  First-party credentials only (session, plugin device token, API key) and,
  on start, part-urls and complete, an upload-link session (surface
  `:upload_link`, scoped by `Direct` to its link's folder and sessions): an
  OAuth grant (an MCP agent, which cannot run the client crypto) is refused
  403.

  Every response is `Cache-Control: no-store`: success bodies carry
  presigned URLs and file keys. Per-file answers come in a 200, each with
  the `status` the same answer has as a whole response
  (`EngramWeb.AttachmentRefusal`).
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

  @batch_errors [
    request_entity_too_large:
      {"`too_many_files`, `batch_too_large` (64 MiB of sealed parts) or `too_many_parts` " <>
         "(10,000 per complete); split the batch", "application/json", Schemas.MessageError},
    payment_required: {"Attachments not on this plan", "application/json", Schemas.LimitError},
    forbidden:
      {"An OAuth grant (MCP agent) credential, or a read-only vault", "application/json",
       Schemas.MessageError},
    unprocessable_entity: {"Malformed request", "application/json", Schemas.MessageError}
  ]

  operation(:start,
    operation_id: "attachment-direct-start",
    summary: "Start client-sealed uploads straight to storage",
    description:
      "Opens a multipart upload per file (up to 50, and 64 MiB of sealed parts to presign) " <>
        "and presigns one UploadPart URL per digest in `part_sha256`, with that part's " <>
        "SHA-256 and exact sealed length signed in. A file with `format: 3` sends " <>
        "`sealed_lens` (each segment's sealed length) instead of `part_sha256` (at most " <>
        "256 MiB of v3 plaintext per call, a larger file alone, and 10,000 `sealed_lens` " <>
        "entries); its session answers the server's plan, `parts` (`n`, `first_seg`, " <>
        "`last_seg`, `len`), and no URL: get them from `part-urls`. 400 `bad_segment_plan` " <>
        "for lengths the plan refuses; 409 `format_unsupported` (`formats: [2]`) when v3 " <>
        "is off, the v3 verify lane is behind or the hourly v3 budget is spent: seal the " <>
        "file as format 2. Per file: a session, `{assembled: true}` " <>
        "for a retried start whose parts storage already assembled (complete it), the " <>
        "committed attachment for a retried start of a completed session, `{via: \"server\"}` " <>
        "(direct transfer off: use the chunked routes), or a refusal with the status the " <>
        "chunked start gives (402, 409 `upload_id_conflict` (a retry whose path, size, key, " <>
        "format or `sealed_lens` differ) or `direct_refused_unverified`, " <>
        "415, 422, 429). A rotation drain answers 503 `reason: \"drain\"`: use the server " <>
        "routes. URLs live 10 minutes.",
    tags: ["Attachments"],
    request_body:
      {"Files", "application/json", Schemas.AttachmentDirectStartRequest, required: true},
    responses:
      [
        ok: {"Per-file answers", "application/json", Schemas.AttachmentDirectBatch},
        service_unavailable:
          {"`rotation_in_progress` (`reason: \"drain\"` during a rotation drain); retry after " <>
             "`retry-after` seconds", "application/json", Schemas.MessageError}
      ] ++ @batch_errors
  )

  def start(conn, %{"uploads" => items}) when is_list(items) do
    user = conn.assigns.current_user

    case Direct.start(user, conn.assigns.current_vault, items, link: link(conn)) do
      {:ok, results} ->
        json(conn, %{
          uploads: zip(conn, items, results, "client_upload_id", &start_item(conn, &1))
        })

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  def start(conn, _params), do: refuse(conn, {:invalid, :uploads})

  operation(:part_urls,
    operation_id: "attachment-direct-part-urls",
    summary: "Presign more parts of a client-sealed upload",
    description:
      "Presigns the listed parts (64 MiB of sealed parts per call) of an open session and " <>
        "keeps it alive; a format 3 part is signed for its planned length. 409 `upload_not_open` once storage assembled it or it completed, " <>
        "409 `upload_too_old` past 6 days (storage aborts it at 7). Open for sessions " <>
        "already started with direct transfer off or during a rotation drain.",
    tags: ["Attachments"],
    parameters: [id: [in: :path, type: :string, required: true, description: "Upload id"]],
    request_body:
      {"Parts", "application/json", Schemas.AttachmentDirectPartUrlsRequest, required: true},
    responses:
      [
        ok: {"Part URLs", "application/json", Schemas.AttachmentDirectSession},
        not_found: {"No such direct session", "application/json", Schemas.MessageError},
        conflict: {"Not open, or too old", "application/json", Schemas.MessageError},
        service_unavailable: {"`rotation_in_progress`", "application/json", Schemas.MessageError}
      ] ++ @batch_errors
  )

  def part_urls(conn, %{"id" => id} = params) do
    case Direct.part_urls(
           conn.assigns.current_user,
           conn.assigns.current_vault,
           id,
           params["parts"],
           link: link(conn)
         ) do
      {:ok, session} -> json(conn, session(session))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  operation(:complete,
    operation_id: "attachment-direct-complete",
    summary: "Complete client-sealed uploads",
    description:
      "Checks what storage holds for each session (up to 50, 10,000 parts in total), runs " <>
        "every commit gate before storage assembles it, assembles it and commits the " <>
        "attachment, pending its read-back (`pending: true`; the read-back's verdict is " <>
        "announced on the sync channel). A format 3 session is checked against its plan. " <>
        "Per file: the attachment, or a refusal. Retryable, " <>
        "session kept: 409 `missing_parts` (PUT them, complete again), 409 " <>
        "`version_conflict` with `server_attachment` (the item's `base_hash` is not the live " <>
        "version's: pull it), 503 " <>
        "`rotation_in_progress` (`assembled` says whether storage already holds the file: " <>
        "if so retry complete, never fall back), 502. Terminal, session dropped: 402 quota, " <>
        "409 `direct_refused_unverified`, 422 `bad_part_size`, 404 `upload_gone`. A replayed " <>
        "complete of a committed session returns its attachment, or 404 `upload_superseded` " <>
        "once a later write replaced it (done); 404 `not_found` means no such session.",
    tags: ["Attachments"],
    request_body:
      {"Sessions", "application/json", Schemas.AttachmentDirectCompleteRequest, required: true},
    responses:
      [ok: {"Per-file answers", "application/json", Schemas.AttachmentDirectBatch}] ++
        @batch_errors
  )

  def complete(conn, %{"uploads" => items}) when is_list(items) do
    case Direct.complete(conn.assigns.current_user, conn.assigns.current_vault, items,
           link: link(conn)
         ) do
      {:ok, results} ->
        json(conn, %{uploads: zip(conn, items, results, "upload_id", &complete_item(conn, &1))})

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  def complete(conn, _params), do: refuse(conn, {:invalid, :uploads})

  operation(:download_targets,
    operation_id: "attachment-download-targets",
    summary: "Where to download attachments straight from storage",
    description:
      "For up to 100 `paths` or `ids`: per client-sealed (v2) attachment a GET URL pinned to " <>
        "its stored version (10 minutes) with the file key and segment layout to open it; " <>
        "`formats` lists the formats the client opens (default `[2]`): with 3 listed, a " <>
        "format 3 attachment also carries `format: 3` and its sealed `segment_index`, and " <>
        "items past 1 MiB of `segment_index` in one response answer `{retry: true}` (ask " <>
        "again); without 3, or with the v3 read switch off, it answers `{via: \"server\"}`. " <>
        "`{via: \"server\"}` for older attachments or with direct transfer off (use " <>
        "`GET /api/attachments/{path}?raw=1`); 404 for an unknown, deleted or foreign item; " <>
        "410 `blob_missing` (`reason: \"unverified\"`, with `content_hash`) for a write whose " <>
        "read-back failed; 503 `verify_pending` while it runs. A read: allowed for a " <>
        "read-level credential and a read-only vault.",
    tags: ["Attachments"],
    request_body:
      {"Items", "application/json", Schemas.AttachmentDownloadTargetsRequest, required: true},
    responses:
      [ok: {"Per-item targets", "application/json", Schemas.AttachmentDownloadTargets}] ++
        @batch_errors
  )

  def download_targets(conn, params) do
    {kind, list, field} =
      case params do
        %{"ids" => ids} -> {:ids, ids, :id}
        %{"paths" => paths} -> {:paths, paths, :path}
        _ -> {:paths, nil, :path}
      end

    case Direct.download_targets(
           conn.assigns.current_user,
           conn.assigns.current_vault,
           {kind, list},
           formats: params["formats"]
         ) do
      {:ok, results} ->
        targets =
          Enum.zip_with(list, results, fn given, result ->
            Map.put(target_item(conn, result), field, given)
          end)

        json(conn, %{targets: targets})

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  # ── Items ──────────────────────────────────────────────────────────

  defp start_item(_conn, {:ok, session}), do: Map.put(session(session), :status, 201)

  defp start_item(_conn, {:assembled, id}), do: %{status: 200, upload_id: id, assembled: true}

  defp start_item(_conn, {:committed, att}),
    do: %{status: 200, completed: true, attachment: attachment(att)}

  defp start_item(_conn, {:error, :via_server}), do: %{via: "server"}
  defp start_item(conn, {:error, reason}), do: item_refusal(conn, reason)

  defp complete_item(_conn, {:ok, att}),
    do: %{status: 200, pending: att.verified == nil, attachment: attachment(att)}

  defp complete_item(conn, {:error, reason}), do: item_refusal(conn, reason)

  defp target_item(_conn, :via_server), do: %{via: "server"}

  # Past this response's segment index cap (v3): ask again.
  defp target_item(_conn, :retry), do: %{retry: true}

  defp target_item(_conn, {:ok, %{att: att, url: url, file_key: key, expires_at: exp} = t}) do
    %{
      status: 200,
      url: url,
      expires_at: exp,
      file_key: Base.encode64(key),
      upload_id: att.upload_id,
      segment_size: att.segment_size,
      segment_count: att.segment_count,
      storage_version_id: att.storage_version_id
    }
    |> Map.merge(Map.delete(attachment(att), :path))
    |> Map.merge(t.fields)
  end

  # The server read's 410 contract, so a client runs the same heal.
  defp target_item(_conn, {:error, {:unverified, att}}),
    do: %{
      status: 410,
      error: "attachment content missing",
      code: "blob_missing",
      reason: "unverified",
      content_hash: att.content_hash
    }

  defp target_item(_conn, {:error, :verify_pending}),
    do: %{
      status: 503,
      error: "attachment is being verified",
      code: "verify_pending",
      retry_after: Engram.Attachments.verify_retry_after_s()
    }

  defp target_item(_conn, {:error, :blob_missing}),
    do: %{status: 410, error: "attachment content missing", code: "blob_missing"}

  defp target_item(_conn, {:error, {:storage, _}}),
    do: %{status: 502, error: "failed to fetch attachment from storage"}

  defp target_item(_conn, {:error, :not_found}), do: %{status: 404, error: "not_found"}
  defp target_item(conn, {:error, reason}), do: item_refusal(conn, reason)

  defp item_refusal(conn, reason) do
    case AttachmentRefusal.reply(conn.assigns.current_user, reason) do
      {status, body, headers} ->
        AttachmentRefusal.track(conn, status, body)

        body
        |> Map.put(:status, status)
        |> retry_after(headers)

      nil ->
        %{status: 500, error: "internal error"}
    end
  end

  defp retry_after(body, headers) do
    case List.keyfind(headers, "retry-after", 0) do
      {_, s} -> Map.put(body, :retry_after, String.to_integer(s))
      nil -> body
    end
  end

  # Request order; each answer carries the id the client sent with it.
  defp zip(_conn, items, results, field, fun) do
    Enum.zip_with(items, results, fn item, result ->
      given = if is_map(item) and is_binary(item[field]), do: item[field]
      answer = fun.(result)
      Map.put(answer, :upload_id, given || answer[:upload_id])
    end)
  end

  # v2: `part_size` and `urls`. v3: `format` and, at start, the plan
  # (`parts`, no URL) or, from part-urls, `urls`.
  defp session(%{format: 3} = s),
    do: Map.take(s, [:upload_id, :format, :part_count, :parts, :expires_at, :urls])

  defp session(s),
    do: %{
      upload_id: s.upload_id,
      part_size: s.part_size,
      part_count: s.part_count,
      expires_at: s.expires_at,
      urls: s.urls
    }

  defp attachment(att), do: AttachmentsController.serialize_metadata(att)

  # ── Gates ──────────────────────────────────────────────────────────

  # An upload-link session's link (`Plugs.Auth`), scoping every call in
  # `Direct`; nil for any other credential.
  defp link(conn), do: conn.assigns[:upload_link]

  defp refuse(conn, reason), do: AttachmentRefusal.send_refusal(conn, reason)

  defp no_store(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")
end
