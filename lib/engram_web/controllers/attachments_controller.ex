defmodule EngramWeb.AttachmentsController do
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs
  alias EngramWeb.AttachmentRawResponse
  alias EngramWeb.AttachmentRefusalTelemetry
  alias EngramWeb.Plugs.SettleUnreadBody
  alias EngramWeb.RequestMeta
  alias EngramWeb.Schemas

  alias Engram.Attachments
  alias Engram.Attachments.Format
  alias Engram.Billing
  alias Engram.Crypto
  alias Engram.FileTime
  alias Engram.Links
  alias Engram.Notes.PathSanitizer
  alias Engram.PromEx.AttachmentReads
  alias Engram.Storage.MimeWhitelist

  action_fallback EngramWeb.FallbackController

  # A controller plug, not a line in the action: the fallback (422 changeset)
  # renders with the conn the action was CALLED with, so a before_send
  # registered inside the action would miss it.
  plug AttachmentRefusalTelemetry when action == :upload

  operation(:upload,
    operation_id: "attachments-upload",
    summary: "Upload an attachment",
    description:
      "Uploads an attachment to the vault's storage backend. Send the raw bytes as " <>
        "`application/octet-stream` with `path`, `mtime` and optional `mime_type` in the query " <>
        "string, or (legacy) base64 JSON. Attachments are a paid-tier feature (402 on Free, which " <>
        "is also limited to text MIME types), any file type is accepted except executables, " <>
        "whose extension returns 415 (`extension_not_allowed`), and notes (`.md`, `.canvas`), " <>
        "whose path returns 422 (`note_path`), " <>
        "the file must be within the per-plan size and total-quota limits (402), a path in a new " <>
        "folder must fit the plan's folder limit (402 `folders_cap_exceeded`), a raw body " <>
        "over the request ceiling returns 413, a raw body that stalls returns 408, a non-numeric " <>
        "`mtime`, or a `mime_type` with illegal bytes (`invalid_mime_type`), returns 422, " <>
        "and a storage backend failure returns 502. " <>
        "An optional `base_hash` (the `content_hash` you last read) makes the write compare-and-swap: " <>
        "if the attachment changed since, it returns 409 `version_conflict` with the current attachment.",
    tags: ["Attachments"],
    parameters: [
      path: [
        in: :query,
        type: :string,
        required: false,
        description: "Vault-relative path. Required for an octet-stream body."
      ],
      mtime: [
        in: :query,
        type: :number,
        required: false,
        description: "File mtime in seconds (octet-stream body)."
      ],
      mime_type: [
        in: :query,
        type: :string,
        required: false,
        description: "MIME override; detected from the extension when absent (octet-stream body)."
      ],
      base_hash: [
        in: :query,
        type: :string,
        required: false,
        description:
          "Compare-and-swap guard (octet-stream body): the content_hash you last read. " <>
            "If the attachment changed since, the upload returns 409 instead of overwriting."
      ]
    ],
    request_body: %OpenApiSpex.RequestBody{
      description: "Attachment bytes",
      required: true,
      content: %{
        "application/octet-stream" => %OpenApiSpex.MediaType{
          schema: %OpenApiSpex.Schema{type: :string, format: :binary}
        },
        "application/json" => %OpenApiSpex.MediaType{schema: Schemas.UploadAttachmentRequest}
      }
    },
    responses: [
      service_unavailable:
        {"`rotation_in_progress`: an encryption key rotation holds the account; retry after " <>
           "`retry-after` seconds.", "application/json", Schemas.MessageError},
      ok: {"Uploaded", "application/json", Schemas.AttachmentResponse},
      bad_request: {"Invalid base64", "application/json", Schemas.MessageError},
      conflict:
        {"`version_conflict`: stale `base_hash`", "application/json",
         Schemas.AttachmentVersionConflict},
      payment_required:
        {"Attachments require a paid plan / quota", "application/json", Schemas.LimitError},
      request_timeout:
        {"Raw body stalled before it finished", "application/json", Schemas.MessageError},
      request_entity_too_large:
        {"Raw body over the request ceiling", "application/json", Schemas.MessageError},
      unsupported_media_type:
        {"Executable extension not allowed", "application/json", Schemas.MimeRejected},
      unprocessable_entity:
        {"Missing/invalid content, invalid mime_type, or `note_path`: `.md` and `.canvas` " <>
           "files are notes, not attachments", "application/json", Schemas.MessageError},
      bad_gateway: {"Storage backend failure", "application/json", Schemas.MessageError}
    ]
  )

  # Free-tier launch §4.5 — attachments are a paid-tier feature. Gate at the
  # top of the upload action so Free users 402 BEFORE any S3 work, file
  # parsing, or DB allocation. `attachments_enabled` resolves through the
  # same plan/override pipeline as every other limit key.
  def upload(conn, params) do
    user = conn.assigns.current_user

    case Attachments.attachments_feature(user) do
      :ok -> do_upload_gated(conn, user, params)
      {:error, :attachments_disabled} -> attachments_disabled(conn)
    end
  end

  defp do_upload_gated(conn, user, params) do
    case params do
      %{"mime_type" => mime} when mime != nil and not is_binary(mime) ->
        conn |> put_status(422) |> json(%{error: "mime_type must be a string"})

      %{"path" => path} when is_binary(path) and path != "" ->
        do_upload_gated(conn, user, params, path)

      _ ->
        conn |> put_status(422) |> json(%{error: "path is required"})
    end
  end

  defp do_upload_gated(conn, user, params, path) do
    vault = conn.assigns.current_vault
    explicit_mime = params["mime_type"]
    effective_mime = explicit_mime || MimeWhitelist.detect_mime(path)

    # The shared plan gate (`Attachments.plan_gate/2`, which
    # `upsert_attachment/3` runs again) answered here too, before the body is
    # read and ahead of the generic MimeWhitelist, so the upgrade path (402)
    # beats the "rejected globally" shape (415) at no body-read cost.
    with :ok <- Attachments.plan_gate(user, effective_mime),
         :ok <- upload_gate(effective_mime, path) do
      if AttachmentRefusalTelemetry.raw_body?(conn),
        do: upload_raw(conn, user, vault, params),
        # compat(plugin): raw_attachment_upload - remove when plugin floor includes Engram-obsidian#555 (#1877)
        else: do_upload(conn, user, vault, params)
    else
      {:error, :invalid_path} ->
        invalid_path(conn)

      {:error, :invalid_mime} ->
        conn |> put_status(422) |> json(%{error: "invalid_mime_type"})

      {:error, {:extension_not_allowed, ext}} ->
        conn
        |> put_status(415)
        |> json(%{error: "extension_not_allowed", extension: ext})

      {:error, reason}
      when reason in [:attachments_disabled, :attachment_must_be_text, :note_path] ->
        EngramWeb.AttachmentRefusal.send_refusal(conn, reason)
    end
  end

  # Plug.Parsers passes octet-stream through unread, so the body is read here,
  # after every gate, and never past the smaller of the plan's per-file cap
  # and the endpoint's body ceiling. A declared content-length over that bound,
  # or over the remaining attachment quota, is refused without reading at all
  # (a quota refusal used to cost the whole body read first: 12-13 s per 402
  # in the 2026-10-19 bulk-upload storm).
  defp upload_raw(conn, user, vault, params) do
    {limit, bound_by} = raw_read_limit(user)

    with {:ok, mtime} <- parse_mtime(params["mtime"]),
         :ok <- check_declared_length(conn, limit),
         # Once, here: a KMS stall is answered before the body is read, and
         # the checks and the upsert below never ask KMS again.
         {:ok, user} <- Crypto.ensure_dek_loaded(user),
         :ok <- check_declared_quota(conn, user, vault, params["path"]),
         :ok <- Attachments.check_folder_cap(user, vault, params["path"]) do
      params = params |> Map.put("mtime", mtime) |> Map.put(:folder_checked, true)
      read_raw(conn, user, vault, params, limit, bound_by)
    else
      :invalid_mtime ->
        conn
        |> put_status(422)
        |> json(%{error: "mtime must be a finite number"})

      :too_large ->
        conn |> too_large(limit, bound_by)

      {:error, {:storage_cap_reached, used, cap}} ->
        quota_exceeded(conn, used, cap)

      {:error, {:folders_cap_reached, _, _} = reason} ->
        EngramWeb.AttachmentRefusal.send_refusal(conn, reason)

      # A DEK that could not be loaded or created.
      {:error, _reason} = error ->
        error
    end
  end

  defp check_declared_quota(conn, user, vault, path) do
    case RequestMeta.declared_length(conn) do
      n when is_integer(n) -> Attachments.check_storage_cap(user, vault, path, n)
      nil -> :ok
    end
  end

  # Free-tier launch §4.5 — paid user over lifetime attachment quota.
  defp quota_exceeded(conn, used, cap),
    do:
      EngramWeb.LimitResponse.halt(
        conn,
        "attachments_quota_exceeded",
        :attachment_bytes_cap,
        cap,
        used
      )

  # Reads limit + 1 so "more than limit" is decided by size, not by the tag.
  # Bandit returns `:more` when it hits `length` even if the body ended there
  # (HTTP/1 chunked: deps/bandit/lib/bandit/http1/socket.ex:270, bandit
  # 1.12.5), and HTTP/2 also returns `:more` on a read timeout with whatever
  # arrived (deps/bandit/lib/bandit/http2/stream.ex:283). So `:more` with at
  # most `limit` bytes is a stalled client, not an oversized file.
  defp read_raw(conn, user, vault, params, limit, bound_by) do
    case read_raw_body(conn, limit + 1) do
      {_, body, conn} when byte_size(body) > limit ->
        conn |> too_large(limit, bound_by)

      {:ok, body, conn} ->
        do_upload(conn, user, vault, Map.put(params, :content, body))

      {:more, _partial, conn} ->
        conn
        |> SettleUnreadBody.close_after()
        |> put_status(408)
        |> json(%{error: "request body timed out"})

      {:error, _reason} ->
        conn
        |> SettleUnreadBody.close_after()
        |> put_status(400)
        |> json(%{error: "could not read request body"})
    end
  end

  # HTTP/1 Bandit raises on a read timeout instead of returning `:more`. A
  # client that stops sending is a client condition, answered with the same
  # 408 as the HTTP/2 `:more` case rather than surfacing as a crash. Any other
  # Bandit error (a malformed chunk, a client that hung up) still raises.
  @doc false
  def read_raw_body(conn, length) do
    EngramWeb.Plugs.CacheRawBody.read_traced(
      conn,
      [length: length] ++ EngramWeb.Endpoint.body_read_opts()
    )
  rescue
    e in Bandit.HTTPError ->
      if e.plug_status == :request_timeout,
        do: {:more, "", conn},
        else: reraise(e, __STACKTRACE__)
  end

  defp too_large(conn, limit, :plan),
    do: EngramWeb.LimitResponse.halt(conn, "file_too_large", :max_file_bytes, limit, nil)

  defp too_large(conn, _limit, :ceiling),
    do: conn |> put_status(413) |> json(%{error: "request_too_large"})

  defp check_declared_length(conn, limit) do
    case RequestMeta.declared_length(conn) do
      n when is_integer(n) and n > limit -> :too_large
      _ -> :ok
    end
  end

  # Same contract as the JSON path: a number or absent (stored as nil).
  # Query values are strings, so parse here, before any storage PUT, rather
  # than let the changeset reject it after the blob is already written.
  # Float.parse/1 refuses NaN, inf and overflow (1e400).
  defp parse_mtime(nil), do: {:ok, nil}

  defp parse_mtime(value) when is_binary(value) do
    case Float.parse(value) do
      {mtime, ""} -> {:ok, mtime}
      _ -> :invalid_mtime
    end
  end

  defp parse_mtime(_), do: :invalid_mtime

  defp raw_read_limit(user) do
    ceiling = EngramWeb.Endpoint.max_body_bytes()

    # cap/2 decodes the unlimited sentinel to nil. It fails open on a corrupt
    # row, which is safe here: this only bounds the read, and
    # Attachments.validate_size/2 still gates the bytes. Any other negative is
    # unlimited too, as in validate_size/2.
    case Billing.cap(user, :max_file_bytes) do
      n when is_integer(n) and n >= 0 and n < ceiling -> {n, :plan}
      _ -> {ceiling, :ceiling}
    end
  end

  defp do_upload(conn, user, vault, params) do
    # The client boundary's one strict file-time check (`Engram.FileTime`).
    case FileTime.check(params, ~w(mtime)) do
      :ok -> store_upload(conn, user, vault, params)
      {:error, name} -> conn |> put_status(422) |> json(%{error: "#{name} is out of range"})
    end
  end

  defp store_upload(conn, user, vault, params) do
    {result, timings} = Attachments.timed_upsert_attachment(user, vault, params)

    case result do
      {:ok, att} ->
        :telemetry.execute(
          [:engram, :attachments, :upload],
          Map.put(timings, :bytes, att.size_bytes || 0),
          %{}
        )

        json(conn, %{attachment: serialize_metadata(att)})

      {:error, :invalid_base64} ->
        conn |> put_status(400) |> json(%{error: "invalid base64 content"})

      {:error, :missing_content} ->
        conn |> put_status(422) |> json(%{error: "content_base64 is required"})

      {:error, {:too_large, limit}} ->
        # Free-tier launch §4.5 — single file over per-plan max_file_bytes.
        EngramWeb.LimitResponse.halt(
          conn,
          "file_too_large",
          :max_file_bytes,
          limit,
          nil
        )

      {:error, {:storage_cap_reached, used, limit}} ->
        quota_exceeded(conn, used, limit)

      {:error, {:folders_cap_reached, _, _} = reason} ->
        EngramWeb.AttachmentRefusal.send_refusal(conn, reason)

      {:error, {:storage, _reason}} ->
        conn |> put_status(502) |> json(%{error: "failed to upload to storage backend"})

      # A rotation that started after RotationLockCheck let the request in.
      {:error, :rotation_in_progress} ->
        EngramWeb.Plugs.RotationLockCheck.halt_rotating(conn)

      {:error, {:stale_base, _} = reason} ->
        EngramWeb.AttachmentRefusal.send_refusal(conn, reason)

      # Defense in depth: the context enforces the gate too. The pre-check
      # above answers first on the HTTP path; these keep a context rejection
      # from falling into the changeset clause below.
      {:error, :invalid_path} ->
        invalid_path(conn)

      {:error, :invalid_mime} ->
        conn |> put_status(422) |> json(%{error: "invalid_mime_type"})

      {:error, {:extension_not_allowed, ext}} ->
        conn |> put_status(415) |> json(%{error: "extension_not_allowed", extension: ext})

      {:error, :note_path} ->
        EngramWeb.AttachmentRefusal.send_refusal(conn, :note_path)

      # The path was rewritten under us on every retry (Attachments'
      # reprepare loop): 409 via the fallback, the client retries.
      {:error, :conflict} = error ->
        error

      # A changeset, or a DEK that could not be loaded or created.
      {:error, _reason} = error ->
        error
    end
  end

  operation(:rename,
    operation_id: "attachments-rename",
    summary: "Rename / move an attachment",
    description:
      "Moves the attachment from `old_path` to `new_path`. Requires a plan with attachments " <>
        "enabled (402 otherwise). Returns 404 when the source is missing, 409 when the target " <>
        "path already exists, 415 when the new path has an executable extension, and 422 " <>
        "`note_path` when it is a note's (`.md` or `.canvas`).",
    tags: ["Attachments"],
    request_body: {"Old + new path", "application/json", Schemas.RenameRequest, required: true},
    responses: [
      ok: {"Renamed", "application/json", Schemas.AttachmentRenameResponse},
      payment_required:
        {"Attachments require a paid plan", "application/json", Schemas.LimitError},
      not_found: {"No such attachment", "application/json", Schemas.MessageError},
      conflict: {"Target exists", "application/json", Schemas.MessageError},
      unprocessable_entity:
        {"`invalid_path`, or `note_path`: the new path is a note's (`.md` or `.canvas`)",
         "application/json", Schemas.MessageError},
      unsupported_media_type:
        {"New path has an executable extension", "application/json", Schemas.MimeRejected}
    ]
  )

  def rename(conn, %{"old_path" => old_path, "new_path" => new_path}) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    # `attachments_enabled` is checked inside `move_attachment/4`, not here —
    # MCP's `move_attachment` tool calls that same function and was ungated
    # while the check lived in this action. The 402 rendering stays.
    case Attachments.move_attachment(user, vault, old_path, new_path) do
      {:ok, att} ->
        json(conn, %{
          renamed: true,
          old_path: old_path,
          new_path: new_path,
          attachment: serialize_metadata(att)
        })

      {:error, :feature_not_available} ->
        attachments_disabled(conn)

      {:error, {:extension_not_allowed, ext}} ->
        conn |> put_status(415) |> json(%{error: "extension_not_allowed", extension: ext})

      {:error, :note_path} ->
        EngramWeb.AttachmentRefusal.send_refusal(conn, :note_path)

      # `:conflict`, `:not_found`, `:invalid_path`, or a DEK that could not be
      # loaded or created.
      {:error, _reason} = error ->
        error
    end
  end

  operation(:batch_move,
    operation_id: "attachments-batch-move",
    summary: "Move attachments to a folder (idempotent)",
    description:
      "Moves multiple attachments (by path) into `target_folder` and returns the moved count. " <>
        "Requires a plan with attachments enabled (402 otherwise) and the `X-Idempotency-Key` header. " <>
        "Returns 404/409 (with the offending `item_path`) if an item is missing or conflicts at the target.",
    tags: ["Attachments"],
    request_body:
      {"Paths + target folder", "application/json", Schemas.AttachmentBatchMoveRequest,
       required: true},
    responses: [
      ok: {"Moved count", "application/json", Schemas.MovedCount},
      bad_request: {"Missing params", "application/json", Schemas.MessageError},
      payment_required:
        {"Attachments require a paid plan", "application/json", Schemas.LimitError},
      not_found: {"An item was not found", "application/json", Schemas.BatchItemError},
      conflict: {"An item conflicts at target", "application/json", Schemas.BatchItemError},
      unsupported_media_type:
        {"An item has an executable extension (stored while the self-host bypass was on)",
         "application/json", Schemas.MimeRejected},
      unprocessable_entity:
        {"Target path cleans to nothing, or `note_path`: an item is stored at a note's path " <>
           "(`.md` or `.canvas`)", "application/json", Schemas.Error}
    ]
  )

  def batch_move(conn, %{"paths" => paths, "target_folder" => target}) when is_list(paths) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    # Gated like rename/upload: moving attachments is "using" the feature, so a
    # plan without :attachments_enabled gets a 402 (delete stays ungated below).
    # The check itself lives in `Attachments.batch_move/4` so every transport
    # inherits it; this action only renders the refusal.
    case Attachments.batch_move(user, vault, paths, target) do
      {:ok, %{moved: n}} ->
        body = %{moved: n}

        EngramWeb.Plugs.IdempotencyKey.remember(conn, %{status: 200, body: body})

        json(conn, body)

      {:error, :feature_not_available} ->
        attachments_disabled(conn)

      # item_path shapes stay inline: the fallback's {:conflict, id}/
      # {:not_found, id} clauses render item_id, and these carry file
      # PATHS. Only the terminal 500 falls through.
      {:error, {:conflict, p}} ->
        conn |> put_status(409) |> json(%{error: "conflict", item_path: p})

      {:error, {:not_found, p}} ->
        conn |> put_status(404) |> json(%{error: "not_found", item_path: p})

      {:error, {:extension_not_allowed, ext}} ->
        conn |> put_status(415) |> json(%{error: "extension_not_allowed", extension: ext})

      {:error, :note_path} ->
        EngramWeb.AttachmentRefusal.send_refusal(conn, :note_path)

      {:error, _} = error ->
        error
    end
  end

  def batch_move(conn, _params) do
    conn |> put_status(400) |> json(%{error: "missing required params: paths, target_folder"})
  end

  # Intentionally NOT billing-gated: deleting is cleanup, never trap a downgraded
  # user with attachments they can't remove. Mirrors notes-delete staying open.
  operation(:batch_delete,
    operation_id: "attachments-batch-delete",
    summary: "Delete attachments by path (idempotent)",
    description:
      "Deletes multiple attachments by path and returns the deleted count. Deliberately not " <>
        "billing-gated so a downgraded user can always clean up. Requires the `X-Idempotency-Key` " <>
        "header for safe retries.",
    tags: ["Attachments"],
    request_body:
      {"Paths", "application/json", Schemas.AttachmentBatchDeleteRequest, required: true},
    responses: [
      ok: {"Deleted count", "application/json", Schemas.DeletedCount},
      bad_request: {"Missing paths", "application/json", Schemas.MessageError}
    ]
  )

  def batch_delete(conn, %{"paths" => paths}) when is_list(paths) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    # `{:error, :batch_too_large}` falls through to the action_fallback (422).
    device = EngramWeb.OriginDevice.from_conn(conn)

    with {:ok, %{deleted: n}} <-
           Attachments.batch_delete(user, vault, paths, origin_device_id: device) do
      body = %{deleted: n}
      EngramWeb.Plugs.IdempotencyKey.remember(conn, %{status: 200, body: body})
      json(conn, body)
    end
  end

  def batch_delete(conn, _params) do
    conn |> put_status(400) |> json(%{error: "missing required param: paths"})
  end

  # Read-only and ungated like the downloads it replaces: a downgraded user
  # can still pull what they already have.
  operation(:hash_match,
    operation_id: "attachments-hash-match",
    summary: "Find attachments the server holds byte-identical to local files",
    description:
      "Takes up to #{Engram.Batch.batch_request_max()} `{path, plaintext_digest}` pairs, the " <>
        "digest being the file's v2 " <>
        "plaintext digest (SHA-256 over the 4-byte big-endian count of 8 MiB chunks followed " <>
        "by each chunk's SHA-256) as 64 hex characters. Returns the pairs whose live " <>
        "attachment holds exactly those bytes, with its `content_hash`, so a sync client can " <>
        "skip downloading them. Reads no file content. 400 for a malformed pair, 422 over the cap.",
    tags: ["Attachments"],
    request_body:
      {"Paths and digests", "application/json", Schemas.AttachmentHashMatchRequest,
       required: true},
    responses: [
      ok: {"Matches", "application/json", Schemas.AttachmentHashMatchResponse},
      bad_request: {"Malformed pairs", "application/json", Schemas.MessageError},
      unprocessable_entity: {"Too many pairs", "application/json", Schemas.Error}
    ]
  )

  def hash_match(conn, %{"items" => items}) when is_list(items) do
    # The cap before any decode: an oversized body is refused (422) unread.
    with :ok <- Engram.Batch.check_request_size(items),
         {:ok, pairs} <- digest_pairs(items),
         {:ok, matches} <-
           Attachments.match_digests(conn.assigns.current_user, conn.assigns.current_vault, pairs) do
      json(conn, %{matches: matches})
    else
      :error -> hash_match_bad_request(conn)
      {:error, _} = error -> error
    end
  end

  def hash_match(conn, _params), do: hash_match_bad_request(conn)

  defp hash_match_bad_request(conn) do
    conn
    |> put_status(400)
    |> json(%{error: "items must be a list of {path, plaintext_digest} (64 hex chars)"})
  end

  defp digest_pairs(items) do
    Enum.reduce_while(items, {:ok, []}, fn
      %{"path" => path, "plaintext_digest" => hex}, {:ok, acc}
      when is_binary(path) and path != "" and is_binary(hex) and byte_size(hex) == 64 ->
        case Base.decode16(hex, case: :mixed) do
          {:ok, digest} -> {:cont, {:ok, [{path, digest} | acc]}}
          :error -> {:halt, :error}
        end

      _, _ ->
        {:halt, :error}
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      :error -> :error
    end
  end

  operation(:index,
    operation_id: "attachments-index",
    summary: "List attachments (metadata only)",
    description:
      "Returns metadata (path, MIME type, size, timestamps — no bytes) for the attachments in " <>
        "the current vault, one page at a time (`cursor`, `limit`; follow `next_cursor` until null, `truncated` says more remain; ordered by id). " <>
        "Returns 400 for an invalid cursor and 500 if the listing fails.",
    tags: ["Attachments"],
    parameters: EngramWeb.Schemas.Paging.parameters(),
    responses: [
      ok: {"Attachments", "application/json", Schemas.AttachmentsResponse},
      bad_request: {"Invalid cursor", "application/json", Schemas.Error},
      internal_server_error: {"Listing failed", "application/json", Schemas.MessageError}
    ]
  )

  def index(conn, params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    # The whole tree sidebar depends on this; handle a list failure explicitly
    # (logged 500 body) instead of a bare-match MatchError stacktrace.
    case Attachments.list_attachments_page(user, vault, Engram.Pager.rest_opts(params)) do
      {:ok, %{attachments: atts, next_cursor: next}} ->
        json(
          conn,
          Map.merge(Engram.Pager.page_meta(next), %{
            attachments:
              Enum.map(atts, fn a ->
                %{
                  id: a.id,
                  path: a.path,
                  mime_type: a.mime_type,
                  size_bytes: a.size_bytes,
                  mtime: FileTime.mtime(a),
                  content_hash: a.content_hash,
                  updated_at: a.updated_at
                }
              end)
          })
        )

      {:error, :invalid_cursor} ->
        conn |> put_status(400) |> json(%{error: "invalid_cursor"})

      {:error, reason} ->
        require Logger

        Logger.error(
          "Failed to list attachments",
          Engram.Logger.Metadata.with_category(:error, :sync,
            vault_id: vault.id,
            # Defensive: this branch is not currently reachable — the listing
            # is DB-only and `Repo.all` raises rather than returning `{:error,
            # _}`. Rendered as a label anyway so it cannot become a leak if a
            # storage call is ever added here. The `noqa` this replaced claimed
            # a "bounded ExAws error term"; there is no ExAws call on this path
            # at all, so the note was wrong in both directions.
            reason: Engram.Logger.Metadata.safe_reason(reason)
          )
        )

        conn |> put_status(500) |> json(%{error: "failed to list attachments"})
    end
  end

  operation(:backlinks,
    operation_id: "attachments-backlinks",
    summary: "Notes linking to an attachment",
    description:
      "Notes that link to or embed the attachment with the given UUID, one row per note. " <>
        "Empty when no such attachment exists in this vault.",
    tags: ["Attachments"],
    parameters: [id: [in: :path, type: :string, required: true, description: "Attachment UUID"]],
    responses: [
      ok: {"Backlinks", "application/json", Schemas.Backlinks},
      bad_request: {"Invalid UUID", "application/json", Schemas.Error}
    ]
  )

  def backlinks(conn, %{"id" => id_str}) do
    case Ecto.UUID.cast(id_str) do
      {:ok, id} ->
        user = conn.assigns.current_user
        vault = conn.assigns.current_vault
        json(conn, %{backlinks: Links.backlinks_for_attachment(user, vault.id, id)})

      :error ->
        conn |> put_status(400) |> json(%{error: "invalid id"})
    end
  end

  operation(:show,
    operation_id: "attachments-show",
    summary: "Get an attachment",
    tags: ["Attachments"],
    description:
      "Returns metadata + base64 content by default. Pass `?raw=1` to stream the raw bytes " <>
        "instead; the metadata then rides in `x-engram-content-hash`, `x-engram-mime-type`, " <>
        "`x-engram-mtime` and `x-engram-updated-at` response headers.",
    parameters: [
      path: [in: :path, type: :string, required: true, description: "Attachment path"],
      raw: [
        in: :query,
        type: :string,
        required: false,
        description: "\"1\" streams raw bytes instead of JSON."
      ]
    ],
    responses: [
      ok: {"Attachment", "application/json", Schemas.AttachmentWithContent},
      partial_content:
        {"With `?raw=1` and `Range: bytes=N-` or `bytes=N-M` on a file uploaded in parts: " <>
           "exactly the requested bytes, described by `content-range`.",
         "application/octet-stream", %OpenApiSpex.Schema{type: :string, format: :binary}},
      not_found: {"No such attachment", "application/json", Schemas.MessageError},
      conflict:
        {"`use_raw_download`: the file is too large for the JSON body; use `?raw=1`.",
         "application/json", Schemas.MessageError},
      requested_range_not_satisfiable:
        {"The range starts at or past the end of the file.", "application/json",
         Schemas.MessageError},
      gone:
        {"The row is live but its stored bytes are missing or failed verification " <>
           "(`code: \"blob_missing\"`). Permanent until a new upload replaces them; do not " <>
           "retry as a transient error.", "application/json", Schemas.MessageError},
      service_unavailable:
        {"`code: \"verify_pending\"`: the upload is still being verified; retry after " <>
           "`retry-after` seconds.", "application/json", Schemas.MessageError},
      bad_gateway: {"Storage fetch failed", "application/json", Schemas.MessageError},
      internal_server_error: {"Fetch error", "application/json", Schemas.MessageError}
    ]
  )

  def show(conn, %{"path" => path_parts} = params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault
    path = Path.join(path_parts)

    # The row first, its bytes only once they are needed: a conditional GET
    # answers 304 from row metadata, so a format-v1 file is not fetched from
    # storage and decrypted in full (up to 11 MB) just to be thrown away.
    with {:ok, %{} = meta} <- Attachments.get_attachment_meta(user, vault, path),
         # Before the conditional GET: a pending or failed row answers its
         # error, never a 304 a cache could revalidate it with.
         :ok <- Attachments.servable(meta),
         :send <- raw_conditional(conn, params, meta),
         :ok <- json_fits(params, meta),
         {:ok, att} <-
           Attachments.load_content(user, meta, lazy: partial_raw?(conn, params, meta)) do
      if params["raw"] == "1" do
        conn
        |> raw_headers(att)
        |> send_raw(user, att)
      else
        show_json(conn, att)
      end
    else
      {:ok, nil} -> conn |> put_status(404) |> json(%{error: "attachment not found"})
      {:not_modified, meta} -> conn |> raw_headers(meta) |> send_resp(304, "")
      :use_raw_download -> use_raw_download(conn)
      {:error, reason} -> fetch_error(conn, reason)
    end
  end

  # A v3 file too large for the base64 JSON route is refused before its
  # bytes are loaded: loading opens its first segment through the inflate
  # gate, work and a read slot that answer would throw away. v1 and v2 keep
  # their order (the load first), so their answers are unchanged.
  defp json_fits(%{"raw" => "1"}, _meta), do: :ok

  defp json_fits(_params, meta) do
    if Format.gated?(meta) and meta.size_bytes > EngramWeb.Endpoint.max_body_bytes(),
      do: :use_raw_download,
      else: :ok
  end

  defp use_raw_download(conn), do: conn |> put_status(409) |> json(%{error: "use_raw_download"})

  # A raw HEAD or Range request reads none or only some segments
  # (`send_raw/3`), so the whole-file first-segment read is skipped.
  # A Range header `byte_range/2` ignores (a suffix, a multi-range, a reversed
  # range) is served whole, so it reads eagerly like any full read: a v3
  # gate refusal or a missing object then answers before any header.
  defp partial_raw?(conn, params, meta),
    do:
      params["raw"] == "1" and
        (EngramWeb.Endpoint.head_request?(conn) or
           byte_range(get_req_header(conn, "range"), meta.size_bytes) != :full)

  # A live row with no blob (#2159): permanent, not a storage outage, so not
  # a 5xx a client retries. A segment read reports the same as `:not_found`.
  defp fetch_error(conn, {:storage, reason}) when reason in [:blob_missing, :not_found],
    do:
      conn
      |> put_status(410)
      |> json(%{error: "attachment content missing", code: "blob_missing"})

  # A direct write whose read-back failed (spec 2026-12-09 section 4): the
  # existing missing-blob contract, so every shipped client runs its heal.
  # `reason` is for logs; clients branch on `code`.
  defp fetch_error(conn, :unverified),
    do:
      conn
      |> put_status(410)
      |> json(%{error: "attachment content missing", code: "blob_missing", reason: "unverified"})

  # A v3 read the inflate gate refused (spec 2026-12-16 section 6): the
  # user's ninth concurrent read on this node, or a first segment that
  # waited past its cap. Always before any header. `verify_pending` is the
  # one 503 shipped plugins retry; `reason` is for logs only.
  defp fetch_error(conn, :read_busy) do
    AttachmentReads.busy()

    conn
    |> put_resp_header("retry-after", Integer.to_string(Attachments.verify_retry_after_s()))
    |> put_status(503)
    |> json(%{error: "attachment is being verified", code: "verify_pending", reason: "read_busy"})
  end

  # Its read-back is still running: never served before the verdict.
  defp fetch_error(conn, :verify_pending),
    do:
      conn
      |> put_resp_header(
        "retry-after",
        Integer.to_string(Attachments.verify_retry_after_s())
      )
      |> put_status(503)
      |> json(%{error: "attachment is being verified", code: "verify_pending"})

  defp fetch_error(conn, {:storage, _reason}),
    do: conn |> put_status(502) |> json(%{error: "failed to fetch attachment from storage"})

  # A key that did not load is the retryable 503 of every other route.
  defp fetch_error(conn, reason) do
    if Crypto.transient_dek_error?(reason),
      do: EngramWeb.FallbackController.call(conn, {:error, reason}),
      else: conn |> put_status(500) |> json(%{error: "internal error fetching attachment"})
  end

  # Conditional GET (data-transfer audit D2): the web app re-fetched every
  # image and PDF on each page load. `content_hash` is a keyed HMAC of the
  # plaintext under the owner's DEK, so it changes exactly when the bytes do.
  # WEAK on purpose: Bandit skips gzip for a response with a strong ETag (see
  # the no-transform note below), and weak is all If-None-Match needs. The
  # response stays `private` (Plug's default cache-control): per-user bytes
  # must never sit in a shared cache, and Cloudflare honours `private`.
  #
  # Decided BEFORE the bytes are loaded, and only for a row this caller's
  # tenant-scoped lookup already returned. A load failure (missing blob,
  # storage error) answers before any header is set, so that error body
  # carries no validator a browser could revalidate against.
  #
  # The media type is part of the validator: a re-upload of the same bytes
  # with a new `mime_type` keeps `content_hash`, and browsers keep the cached
  # Content-Type across a 304 (Chromium never takes it from one), so a
  # hash-only ETag would serve the old type until the cache is evicted.
  defp raw_etag(%{content_hash: hash} = att) when is_binary(hash) and hash != "",
    do: ~s(W/"#{hash}.#{mime_tag(att.mime_type)}")

  defp raw_etag(_att), do: nil

  defp mime_tag(mime) do
    <<tag::binary-size(6), _::binary>> = :crypto.hash(:sha256, mime || "")
    Base.url_encode64(tag, padding: false)
  end

  defp raw_conditional(conn, %{"raw" => "1"}, meta) do
    etag = raw_etag(meta)
    if etag && EngramWeb.ETag.matches?(conn, etag), do: {:not_modified, meta}, else: :send
  end

  defp raw_conditional(_conn, _params, _meta), do: :send

  defp raw_headers(conn, att) do
    conn =
      conn
      |> maybe_skip_compression(att.mime_type)
      |> put_metadata_headers(att)

    case raw_etag(att) do
      nil -> conn
      etag -> put_resp_header(conn, "etag", etag)
    end
  end

  defp send_raw(conn, _user, %{content: bytes} = att) when is_binary(bytes) do
    AttachmentReads.served(att, byte_size(bytes))
    AttachmentRawResponse.send(conn, att, inline_safe?(att.mime_type))
  end

  # Format v2: streamed segment by segment, so a Range costs only the
  # segments it touches. The body is trimmed to exactly the requested bytes.
  defp send_raw(conn, user, att) do
    size = att.size_bytes
    head? = EngramWeb.Endpoint.head_request?(conn)
    conn = put_resp_header(conn, "accept-ranges", "bytes")

    case byte_range(get_req_header(conn, "range"), size) do
      # HEAD: the headers from row metadata alone. Streaming the body would
      # read and open every segment only for the adapter to discard it.
      _ when head? ->
        conn
        |> put_resp_header("content-length", Integer.to_string(size))
        |> AttachmentRawResponse.send(%{att | content: ""}, inline_safe?(att.mime_type))

      :full ->
        AttachmentReads.served(att, size)

        conn
        |> put_resp_header("content-length", Integer.to_string(size))
        |> AttachmentRawResponse.send(att, inline_safe?(att.mime_type))

      {first, last} ->
        case Attachments.segment_stream(user, att, first, last) do
          {:ok, stream} ->
            AttachmentReads.served(att, last - first + 1)

            conn
            |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
            |> put_resp_header("content-length", Integer.to_string(last - first + 1))
            |> AttachmentRawResponse.send(
              %{att | content: {:segments, stream}},
              inline_safe?(att.mime_type),
              206
            )

          {:error, reason} ->
            fetch_error(conn, reason)
        end

      :unsatisfiable ->
        conn
        |> put_resp_header("content-range", "bytes */#{size}")
        |> put_status(416)
        |> json(%{error: "range_not_satisfiable"})
    end
  end

  # Only `bytes=N-` and `bytes=N-M`. Anything else (suffix, multi-range, a
  # malformed or repeated header) is ignored and the full body is served,
  # as RFC 9110 allows.
  defp byte_range([header], size) do
    case Regex.run(~r/\Abytes=(\d+)-(\d*)\z/, header) do
      [_, first, ""] -> range_within(String.to_integer(first), nil, size)
      [_, first, last] -> range_within(String.to_integer(first), String.to_integer(last), size)
      nil -> :full
    end
  end

  defp byte_range(_headers, _size), do: :full

  # `last` nil: open-ended `bytes=N-`.
  defp range_within(first, last, _size) when is_integer(last) and last < first, do: :full
  defp range_within(first, _last, size) when first >= size, do: :unsatisfiable
  defp range_within(first, last, size), do: {first, min(last || size - 1, size - 1)}

  # compat(plugin): raw_attachment_download - remove when plugin floor includes Engram-obsidian#555 (#1877)
  defp show_json(conn, %{content: {:segments, _} = content} = att) do
    # The base64 body of a file over the single-request ceiling is the
    # oversized response this ceiling exists to prevent.
    if att.size_bytes > EngramWeb.Endpoint.max_body_bytes() do
      use_raw_download(conn)
    else
      case Attachments.collect(content) do
        {:ok, bytes} -> show_json(conn, %{att | content: bytes})
        {:error, reason} -> fetch_error(conn, reason)
      end
    end
  end

  defp show_json(conn, att) do
    json(conn, %{
      id: att.id,
      path: att.path,
      mime_type: att.mime_type,
      size_bytes: att.size_bytes,
      mtime: FileTime.mtime(att),
      content_hash: att.content_hash,
      # Pre-quoted fragment: the base64 alphabet needs no JSON escaping,
      # so this skips Jason's escape scan over a multi-MB string. Same
      # bytes on the wire (pinned by a byte-identity test).
      content_base64: Jason.Fragment.new([?", Base.encode64(att.content), ?"]),
      created_at: att.created_at,
      updated_at: att.updated_at
    })
  end

  operation(:delete,
    operation_id: "attachments-delete",
    summary: "Delete an attachment",
    description:
      "Deletes the attachment at the given path. Idempotent — always returns `deleted: true` " <>
        "with the path, and is not billing-gated so downgraded users can still remove files.",
    tags: ["Attachments"],
    parameters: [path: [in: :path, type: :string, required: true, description: "Attachment path"]],
    responses: [
      ok: {"Deleted", "application/json", Schemas.AttachmentDeleted},
      conflict:
        {"`conflict`: a file left under a moved folder could not be settled; retry",
         "application/json", Schemas.MessageError},
      internal_server_error: {"Delete failed", "application/json", Schemas.MessageError}
    ]
  )

  def delete(conn, %{"path" => path_parts}) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault
    path = Path.join(path_parts)

    case Attachments.delete_attachment(user, vault, path,
           origin_device_id: EngramWeb.OriginDevice.from_conn(conn)
         ) do
      :ok ->
        json(conn, %{deleted: true, path: path})

      # An attachment heal conflict (`Engram.Attachments.settle/3`): the
      # retryable 409 via the fallback, not a 500.
      {:error, :conflict} = err ->
        err

      {:error, reason} = err ->
        if Crypto.transient_dek_error?(reason),
          do: err,
          else: conn |> put_status(500) |> json(%{error: "failed to delete attachment"})
    end
  end

  operation(:changes,
    operation_id: "attachments-changes",
    summary: "Retired timestamp change feed",
    deprecated: true,
    description:
      "Retired. The timestamp-based attachment change feed has been removed; this endpoint " <>
        "always returns 410 Gone. Clients sync via the CRDT sync socket and `GET /sync/manifest` " <>
        "(current plugin versions already do).",
    tags: ["Attachments"],
    responses: [
      gone: {"Feed retired", "application/json", Schemas.Error}
    ]
  )

  # Retired timestamp feed (zero authenticated prod traffic). The route stays
  # so old clients get an explicit 410 instead of a generic 404.
  def changes(conn, _params) do
    conn
    |> put_status(410)
    |> json(%{
      error: "gone",
      message:
        "The timestamp change feed was removed. Sync via the CRDT sync socket and " <>
          "/sync/manifest (current plugin versions already do)."
    })
  end

  # The upload's path rules, then its type gate: the order the context
  # (`Attachments.upsert_attachment/3`) applies them in.
  defp upload_gate(mime, path) do
    clean = PathSanitizer.sanitize(path)

    with :ok <- PathSanitizer.check(clean),
         :ok <- MimeWhitelist.check(mime, path),
         do: Attachments.note_path_gate(clean)
  end

  @doc false
  def invalid_path(conn), do: EngramWeb.AttachmentRefusal.send_refusal(conn, :invalid_path)

  # Types safe to render inline in the browser on the API origin. Raster images
  # and PDFs are inert; SVG (script via <script>) and HTML/XML (script via
  # markup or XSLT) are NOT — they force-download. Everything not on this list
  # downloads by default.
  defp inline_safe?(nil), do: false

  defp inline_safe?(mime) when is_binary(mime) do
    # Normalize BEFORE matching. `mime_type` is stored verbatim from the
    # uploader (see create/2), so the bare `"image/svg+xml"` clause this used
    # to match on was trivially sidestepped: `image/svg+xml; charset=utf-8`
    # and `image/svg+xml ` both missed the exclusion and fell into the
    # `starts_with?("image/")` allowlist, i.e. an SVG (a script-executing
    # document format) served `inline`.
    #
    # Shared with `MimeWhitelist.check/2` on purpose: the upload gate and this
    # serve gate must agree on what a value MEANS, or the same media type gets
    # opposite answers depending on whitespace. Normalizing here only, as an
    # earlier version of this fix did, was how that split appeared.
    # `servable/1` first: a stored list (`image/png, text/html`, from before
    # the upload gate refused one) is served as octet-stream, so never inline.
    case mime |> MimeWhitelist.servable() |> MimeWhitelist.normalize() do
      "image/svg+xml" -> false
      "application/pdf" -> true
      "text/plain" -> true
      type -> String.starts_with?(type, "image/")
    end
  end

  # Bandit compresses ANY response body when the client sends `Accept-Encoding:
  # gzip`: `Bandit.Compression.negotiate_content_encoding/2` defaults `compress`
  # to true, and `new/5` applies NO content-type check. So a PNG, PDF or video
  # gets deflated on the way out — CPU spent to produce a payload that is
  # usually LARGER than the input. A 2026-08-21 prod profile put
  # `:zlib.append_iolist/2` at 8.57s, 5.79% of all CPU, reached straight from
  # this controller's `action/2`.
  #
  # `cache-control: no-transform` is the one opt-out Bandit honours
  # (`response_indicates_no_transform/1`) that is also semantically correct:
  # RFC 9111 no-transform tells intermediaries not to re-encode the payload,
  # which is exactly the claim being made. The alternatives are worse — a
  # `content-encoding: identity` header is not valid in a response per RFC 9110
  # (identity is an Accept-Encoding-only token), and faking a strong ETag to
  # suppress compression would be a lie about the representation.
  #
  # APPEND, never replace. Phoenix already sets `cache-control: max-age=0,
  # private, must-revalidate` on these responses, so a `put_resp_header/3` with
  # a bare `no-transform` silently drops `private` — quietly making attachment
  # bytes shared-cacheable as a side effect of a CPU fix, which is exactly the
  # class of accident docs/context/edge-cache-request-varying-headers.md is
  # about. Bandit only needs the token present in the list, not alone.
  @doc false
  @spec no_transform_directive() :: String.t()
  def no_transform_directive, do: "no-transform"

  # Types whose bytes are already entropy-coded. Note the exclusions:
  # `image/svg+xml` is XML, `image/bmp` and `image/tiff` are commonly stored
  # uncompressed, and `application/octet-stream` says nothing about the
  # payload — all keep gzip.
  #
  # Deliberately an allow-list, not a deny-list: an unrecognised type keeps
  # compressing, so a stale list costs a little CPU rather than shipping a
  # large payload uncompressed.
  @precompressed_exact MapSet.new(~w(
    application/pdf application/zip application/gzip application/x-gzip
    application/x-7z-compressed application/x-rar-compressed application/x-bzip2
    application/vnd.rar application/epub+zip
    font/woff font/woff2
  ))

  @precompressed_prefixes ~w(video/ audio/)

  @doc false
  @spec precompressed?(String.t() | nil) :: boolean()
  def precompressed?(mime) do
    # Same normalizer as the upload gate and `inline_safe?/1`: a media type
    # must not mean different things to different gates just because it
    # carries a parameter or odd casing.
    case MimeWhitelist.normalize(mime) do
      nil -> false
      "image/svg+xml" -> false
      "image/bmp" -> false
      "image/tiff" -> false
      type -> precompressed_type?(type)
    end
  end

  defp precompressed_type?(type) do
    String.starts_with?(type, "image/") or
      Enum.any?(@precompressed_prefixes, &String.starts_with?(type, &1)) or
      MapSet.member?(@precompressed_exact, type)
  end

  defp maybe_skip_compression(conn, mime) do
    if precompressed?(mime), do: append_no_transform(conn), else: conn
  end

  defp append_no_transform(conn) do
    case get_resp_header(conn, "cache-control") do
      [] ->
        put_resp_header(conn, "cache-control", no_transform_directive())

      [existing | _] ->
        if no_transform_directive() in Plug.Conn.Utils.list(existing) do
          conn
        else
          put_resp_header(conn, "cache-control", existing <> ", " <> no_transform_directive())
        end
    end
  end

  # `content_hash` is a keyed HMAC over the plaintext, scoped to this user's
  # own DEK — it is not derivable by anyone else and tells its owner exactly
  # one thing: whether the bytes they hold are the bytes we hold. Exposing it
  # is what lets a client stop re-sending attachments the server already has
  # (see Engram.Attachments.identical_or_changed/4).
  # One 402 body for `attachments_enabled`, shared by upload/rename/batch_move.
  # Written out three times before, which is three chances for the reason string
  # or the limit key to drift between endpoints that mean the same thing.
  @doc false
  def attachments_disabled(conn),
    do: EngramWeb.AttachmentRefusal.send_refusal(conn, :attachments_disabled)

  # The JSON body's metadata for a `?raw=1` download, so a client can take the
  # bytes without the base64 envelope (`features.raw_attachment_download`).
  # Values encode exactly as the JSON body does (mtime via Jason, so `1.0`
  # stays `1.0`). `x-engram-updated-at` is always present: a client that does
  # not see it is talking to a backend older than these headers. The raw
  # path's security headers (nosniff, CSP, content-disposition) are untouched.
  defp put_metadata_headers(conn, att) do
    [
      {"x-engram-content-hash", att.content_hash},
      {"x-engram-mime-type", att.mime_type},
      {"x-engram-mtime", encode_mtime(FileTime.mtime(att))},
      {"x-engram-updated-at", att.updated_at && DateTime.to_iso8601(att.updated_at)}
    ]
    |> Enum.reduce(conn, fn
      {_name, nil}, conn -> conn
      {name, value}, conn -> put_resp_header(conn, name, value)
    end)
  end

  defp encode_mtime(nil), do: nil
  defp encode_mtime(mtime), do: Engram.Json.encode!(mtime)

  @doc false
  def serialize_metadata(att) do
    %{
      id: att.id,
      path: att.path,
      mime_type: att.mime_type,
      size_bytes: att.size_bytes,
      mtime: FileTime.mtime(att),
      content_hash: att.content_hash,
      created_at: att.created_at,
      updated_at: att.updated_at
    }
  end
end
