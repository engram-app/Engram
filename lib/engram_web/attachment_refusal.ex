defmodule EngramWeb.AttachmentRefusal do
  @moduledoc """
  One table from an attachment upload refusal reason to its HTTP status,
  JSON body and headers, shared by the chunked upload routes (which send
  it as the response) and the direct-upload batch routes (which send it per
  file inside a 200, `status` included, so a client handles a per-file
  refusal exactly as the same refusal of a single-file call).

  Bodies never carry a storage key, an S3 upload id or a presigned URL.
  """

  alias Engram.Attachments
  alias EngramWeb.AttachmentsController
  alias EngramWeb.LimitResponse
  alias EngramWeb.Plugs.RotationLockCheck

  @typedoc "`{status, body, headers}`."
  @type reply :: {pos_integer(), map(), [{String.t(), String.t()}]}

  @doc """
  The reply for `reason`, or nil for one this table does not know (the
  caller hands it to the fallback controller). `user` fills the 402 body's
  tier.
  """
  @spec reply(map() | nil, term()) :: reply() | nil
  def reply(user, :attachments_disabled),
    do: limit(user, "attachments_disabled", :attachments_enabled, false, nil)

  def reply(user, :attachment_must_be_text),
    do: limit(user, "attachment_must_be_text", :attachments_text_only, true, nil)

  def reply(user, {:too_large, max}),
    do: limit(user, "file_too_large", :max_file_bytes, max, nil)

  def reply(user, {:storage_cap_reached, used, cap}),
    do: limit(user, "attachments_quota_exceeded", :attachment_bytes_cap, cap, used)

  def reply(user, {:folders_cap_reached, max, count}),
    do: limit(user, "folders_cap_exceeded", :folders_cap, max, count)

  def reply(_user, {:extension_not_allowed, ext}),
    do: {415, %{error: "extension_not_allowed", extension: ext}, []}

  def reply(_user, :invalid_path), do: {422, %{error: "invalid_path"}, []}

  # A `.md` or `.canvas` path (`Attachments.note_path_gate/1`): final, no
  # retry or other upload route can store it.
  def reply(_user, :note_path),
    do: {422, %{error: "note_path", message: Attachments.note_path_message()}, []}

  def reply(_user, :invalid_mime), do: {422, %{error: "invalid_mime_type"}, []}
  def reply(_user, :mtime_out_of_range), do: {422, %{error: "mtime is out of range"}, []}

  def reply(_user, {:invalid, field}) when is_atom(field),
    do: {422, %{error: "invalid_request", field: Atom.to_string(field)}, []}

  # Retryable: another session completing or being aborted frees a slot.
  def reply(_user, :too_many_uploads),
    do: {429, %{error: "too_many_uploads"}, [{"retry-after", "10"}]}

  def reply(_user, :multipart_unsupported), do: {501, %{error: "multipart_unsupported"}, []}
  def reply(_user, :not_found), do: {404, %{error: "not_found"}, []}

  def reply(_user, reason) when reason in [:bad_part_number, :bad_part_size],
    do: {422, %{error: Atom.to_string(reason)}, []}

  def reply(_user, :upload_completed), do: {409, %{error: "upload_completed"}, []}

  def reply(_user, {:missing_parts, missing}),
    do: {409, %{error: "missing_parts", missing: missing}, []}

  # A stale `base_hash` (#2163), on every upload route: the notes 409's error
  # key, carrying the live row so the client sees its hash.
  def reply(_user, {:stale_base, att}),
    do:
      {409,
       %{
         error: "version_conflict",
         server_attachment: AttachmentsController.serialize_metadata(att)
       }, []}

  def reply(_user, {:storage, _reason}),
    do: {502, %{error: "failed to upload to storage backend"}, []}

  def reply(_user, :rotation_in_progress), do: RotationLockCheck.reply()

  # ── Direct transfer (`Engram.Attachments.Direct`) ──

  # Per file: whether S3 already assembled the session tells the client
  # whether it may fall back (no) or must retry complete (M-1).
  def reply(_user, {:rotation_in_progress, assembled?}),
    do: rotating(%{assembled: assembled?})

  # The rotation drain (spec section 4): nothing assembled; the client
  # sends this file through the server route.
  def reply(_user, :rotation_draining),
    do: rotating(%{reason: "drain", assembled: false, via: "server"})

  def reply(_user, :direct_refused_unverified),
    do: {409, %{error: "direct_refused_unverified", via: "server"}, []}

  def reply(_user, :upload_id_conflict), do: {409, %{error: "upload_id_conflict"}, []}

  # Attachments v3 (spec 2026-12-16 sections 5 and 8): a `sealed_lens` list
  # the server's plan refuses, and a v3 file the write flag, the verify
  # lane or the hourly budget sends back to v2 (`why` is for metrics only).
  def reply(_user, :bad_segment_plan), do: {400, %{error: "bad_segment_plan"}, []}

  def reply(_user, {:format_unsupported, _why}),
    do: {409, %{error: "format_unsupported", formats: [2]}, []}

  def reply(_user, {:not_open, assembled?}),
    do: {409, %{error: "upload_not_open", assembled: assembled?}, []}

  # The bucket aborts a multipart upload 7 days after it started.
  def reply(_user, :upload_too_old), do: {409, %{error: "upload_too_old"}, []}

  # Its multipart upload was aborted (sweep, abort or the 7-day rule).
  def reply(_user, :upload_gone), do: {404, %{error: "upload_gone"}, []}

  # A replayed complete whose session committed, its row since replaced by a
  # later write: done, the client never writes the file over it.
  def reply(_user, :upload_superseded), do: {404, %{error: "upload_superseded"}, []}

  # Staged (MCP) uploads (spec 2026-12-18 section 7): refused for now, use
  # the parts protocol (`use`). `reason`: `disabled` (flag off, no staging
  # bucket, v3 or direct writes off), `busy` (the v3 lane is behind),
  # `budget` (the hourly v3 budget is spent), `too_large` (past it).
  def reply(_user, {:staged_unavailable, reason}),
    do:
      {409,
       %{
         error: "staged_unavailable",
         reason: Atom.to_string(reason),
         use: "/api/attachment-uploads"
       }, []}

  # Small staged files are not being sealed (worker down or far behind).
  # Nothing was opened: retry the same start, no other route.
  def reply(_user, :sealing_busy),
    do: {503, %{error: "sealing_busy"}, [{"retry-after", "30"}]}

  # An empty file takes one raw `POST /api/attachments`
  # (`Direct.staged_min_bytes/0`).
  def reply(_user, :use_single_request), do: {400, %{error: "use_single_request"}, []}

  def reply(_user, reason) when reason in [:too_many_files, :batch_too_large, :too_many_parts],
    do: {413, %{error: Atom.to_string(reason)}, []}

  # Upload links (spec 2026-12-18 section 4.5). A link never overwrites:
  # the page renames the file and retries. A path outside the link's folder
  # is a scope refusal. Over the link's own file or byte limit is the 402
  # shape, naming `link_files` or `link_bytes` (not a plan key: no upgrade
  # lifts it, the user asks for a new link).
  def reply(_user, :exists), do: {409, %{error: "exists"}, []}
  def reply(_user, :outside_link_folder), do: {403, %{error: "outside_link_folder"}, []}

  def reply(_user, {:link_limit, kind}) when kind in [:files, :bytes],
    do: {402, %{"error" => "limit_exceeded", "reason" => "link_#{kind}"}, []}

  def reply(_user, :link_unavailable), do: {401, %{error: "link_unavailable"}, []}

  def reply(_user, _reason), do: nil

  @doc """
  Sends `reply/2`'s answer for `reason` as the response (a 402 recorded as
  a limit hit, as `LimitResponse.halt/5` does), or `{:error, reason}` for
  the fallback controller when the table does not know it.
  """
  @spec send_refusal(Plug.Conn.t(), term()) :: Plug.Conn.t() | {:error, term()}
  def send_refusal(conn, reason) do
    case reply(conn.assigns[:current_user], reason) do
      nil ->
        {:error, reason}

      {status, body, headers} ->
        track(conn, status, body)

        headers
        |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)
        |> EngramWeb.Plugs.Halt.json(status, body)
    end
  end

  @doc "Records a per-item 402 as a limit hit, as the whole-response one is."
  @spec track(Plug.Conn.t(), pos_integer(), map()) :: :ok
  # An upload link's own limit is not a plan limit: not a limit hit.
  def track(_conn, 402, %{"reason" => "link_" <> _}), do: :ok

  def track(conn, 402, body),
    do:
      LimitResponse.track(conn, conn.assigns[:current_user], body["limit_key"] || body["reason"])

  def track(_conn, _status, _body), do: :ok

  defp rotating(extra) do
    {status, body, headers} = RotationLockCheck.reply()
    {status, Map.merge(body, extra), headers}
  end

  defp limit(user, reason, key, value, current),
    do: {402, LimitResponse.body(user, reason, key, value, current), []}
end
