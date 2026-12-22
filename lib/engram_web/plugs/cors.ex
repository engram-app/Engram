defmodule EngramWeb.Plugs.CORS do
  @moduledoc """
  CORS plug — auth is via Bearer token, not cookies, so allowlist is permissive
  on origin but echoes the request Origin when it matches so non-browser clients
  (Obsidian Electron via fetch) get an exact match.

  Config `:cors_origin` accepts:
    * `"*"` — allow any (default for dev/CI when PHX_HOST unset)
    * `"https://x"` — single origin
    * `["https://x", "app://obsidian.md"]` — allowlist; request Origin echoed if in list, else first

  Config `:mcp_app_origins` (env `MCP_APP_ORIGINS`, empty by default) lists
  the sandbox origins MCP Apps hosts render the upload widget under (exact or
  `https://*.domain`, matched by `EngramWeb.OriginMatch`). Such an Origin is
  echoed ONLY on the upload-link routes (`link_route?/2`); everywhere
  else it gets the first-allowlist answer like any unknown origin. This is
  hygiene, not the control: CORS binds browsers only, and an upload-link
  session token resolves on its own routes and nowhere else
  (`Engram.Auth.TokenResolver`). Spec 2026-12-18 section 6.2.
  """

  import Plug.Conn

  alias EngramWeb.OriginMatch

  # Paths whose responses Cloudflare is allowed to CACHE, and which therefore
  # must carry a CONSTANT `access-control-allow-origin`.
  #
  # This list has to mirror the Cache Rule in
  # `engram-infra/main/cloudflare/cache.tf`. Keep them in sync: the edge decides
  # what to cache by PATH, so anything it may store must be pinned here by PATH
  # too. Pinning per-ROUTE instead leaves a gap — a request under the prefix
  # that matches no route (a 404) still gets cached-eligible treatment at the
  # edge while carrying an echoed Origin. Verified live before this existed:
  # `GET /.well-known/oauth-bogus` returned `access-control-allow-origin:
  # <echoed>` with `cf-cache-status: BYPASS`, i.e. the rule matched. Only
  # Phoenix's default `private` on the 404 kept a poisoned entry out of the
  # cache, which is incidental protection, not a designed guard.
  @cacheable_prefixes ["/.well-known/oauth-"]
  @cacheable_exact [
    "/api/openapi",
    "/openapi",
    "/.well-known/mcp/server-card.json",
    "/api/mcp/server-card",
    "/.well-known/ai-catalog.json"
  ]

  # Response headers a cross-origin script may read beyond the CORS-safelisted
  # ones. `retry-after`: the SPA (app.engram.page calling api.engram.page)
  # waits out a 429 by it (frontend/src/api/client.ts); unexposed, it reads as
  # null and the retry never fires. Pinned by frontend/src/api/cors-allowlist.test.ts.
  @api_expose_headers "retry-after"

  def init(opts), do: opts

  def call(conn, _opts) do
    conn = put_cors_headers(conn)

    if conn.method == "OPTIONS" do
      conn
      |> send_resp(200, "")
      |> halt()
    else
      conn
    end
  end

  defp put_cors_headers(conn) do
    conn
    |> put_resp_header("access-control-allow-origin", resolve_origin(conn))
    |> put_resp_header("access-control-allow-methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
    |> put_resp_header(
      "access-control-allow-headers",
      "authorization, content-type, x-vault-id, x-device-id, x-idempotency-key, traceparent, if-none-match"
    )
    |> put_resp_header("access-control-max-age", "86400")
    |> put_resp_header("access-control-expose-headers", expose_headers(conn.request_path))
  end

  # The server-card spec has browsers revalidate with the ETag, which they can
  # only read if it is exposed. Only the cacheable documents send one, and they
  # keep a constant header set (see resolve_origin/1).
  defp expose_headers(path), do: if(cacheable_path?(path), do: "etag", else: @api_expose_headers)

  # `*` on the edge-cached documents, and this is a CORRECTNESS REQUIREMENT of
  # caching them rather than a loosening. The echo below is right for per-request
  # API traffic and fatal for anything a shared cache stores: the body is
  # identical for every caller, so Cloudflare keeps ONE entry, and whichever
  # client fills it decides the header every other client sees for the next
  # 300s. A browser on app.engram.page then gets a document stamped for
  # mcp.engram.page and the fetch is CORS-blocked.
  #
  # `Vary: Origin` is NOT the fix — Cloudflare honours Vary only for
  # Accept-Encoding, so the entry stays shared.
  #
  # `*` is safe HERE specifically: these are unauthenticated public RFC 8414 /
  # RFC 9728 metadata documents and the OpenAPI spec, all already fetchable by
  # anyone with no Origin at all, and `*` is incompatible with credentialed CORS
  # by construction so it cannot widen access to anything holding a token. Do
  # not extend @cacheable_* to a path that answers differently per user.
  defp resolve_origin(%Plug.Conn{request_path: path} = conn) do
    if cacheable_path?(path), do: "*", else: allowlisted_origin(conn)
  end

  defp cacheable_path?(path) do
    path in @cacheable_exact or Enum.any?(@cacheable_prefixes, &String.starts_with?(path, &1))
  end

  defp allowlisted_origin(conn) do
    case Application.get_env(:engram, :cors_origin, "*") do
      "*" ->
        "*"

      # An explicit nil means the key is PRESENT and unconfigured, which
      # `get_env/3`'s default does not cover — and this plug runs on the
      # ENDPOINT, so an unmatched clause here 500s every request on every
      # pipeline, not just one route. Reached for real by any code that
      # "restores" the setting with `put_env(.., nil)` instead of
      # `delete_env/2`. Same meaning as unset.
      nil ->
        "*"

      origin when is_binary(origin) ->
        request_origin = request_origin(conn)
        if app_origin?(conn, request_origin), do: request_origin, else: origin

      [first | _] = allowlist when is_list(allowlist) ->
        request_origin = request_origin(conn)

        cond do
          request_origin && request_origin in allowlist -> request_origin
          app_origin?(conn, request_origin) -> request_origin
          true -> first
        end
    end
  end

  defp request_origin(conn), do: conn |> get_req_header("origin") |> List.first()

  # An MCP Apps host origin, on a link route only.
  defp app_origin?(conn, origin) do
    link_route?(request_method(conn), conn.path_info) and
      OriginMatch.match?(Application.get_env(:engram, :mcp_app_origins, []), origin)
  end

  # A preflight asks for the method of the request it precedes.
  defp request_method(%Plug.Conn{method: "OPTIONS"} = conn) do
    conn |> get_req_header("access-control-request-method") |> List.first() |> to_string()
  end

  defp request_method(conn), do: conn.method

  @doc """
  Whether `method` and `path_info` name one of the upload-link routes:
  `POST /api/upload-links/redeem` and the `token_surface: :upload_link`
  routes (three direct uploads and the log ingest). Pinned against `Router.__routes__/0` by
  `CORSAppOriginsTest`. Runs after `HostRewrite`, so `api.*` paths already
  carry their `/api` prefix.
  """
  @spec link_route?(String.t(), [String.t()]) :: boolean()
  def link_route?("POST", ["api", "upload-links", "redeem"]), do: true
  def link_route?("POST", ["api", "attachment-uploads", "direct"]), do: true
  def link_route?("POST", ["api", "attachment-uploads", "complete"]), do: true
  def link_route?("POST", ["api", "attachment-uploads", _id, "part-urls"]), do: true
  def link_route?("POST", ["api", "logs"]), do: true
  def link_route?(_method, _path_info), do: false
end
