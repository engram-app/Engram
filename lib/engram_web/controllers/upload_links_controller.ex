defmodule EngramWeb.UploadLinksController do
  @moduledoc """
  `POST /api/upload-links/redeem {token}` (spec 2026-12-18 section 4.3):
  the upload page trades a single-use link token for a session token. No
  bearer; rate limited per address (`:rate_limit_auth`) before this runs.
  Logic lives in `Engram.Attachments.UploadLinks`.

  Every failure (used, expired, revoked, unknown, malformed, flag off) is
  one `410 {error: "link_unavailable"}`. Answers are `Cache-Control:
  no-store`: the success body carries the session token.
  """
  use EngramWeb, :controller

  alias Engram.Attachments.UploadLinks

  def redeem(conn, params) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case UploadLinks.redeem(params["token"]) do
      {:ok, reply} -> json(conn, reply)
      {:error, :link_unavailable} -> conn |> put_status(410) |> json(%{error: "link_unavailable"})
    end
  end
end
