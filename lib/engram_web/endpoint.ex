defmodule EngramWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :engram

  # Wraps the plug pipeline in a rescue that reports any unhandled
  # exception to Sentry before re-raising. No-op when SENTRY_DSN is
  # unset (dev/test/self-host).
  use Sentry.PlugCapture

  socket "/socket", EngramWeb.UserSocket,
    websocket: [
      check_origin: {__MODULE__, :check_origin, []},
      connect_info: [:user_agent],
      # Frame meter (message rate + wire bytes). V1 kept so old clients still
      # negotiate, matching Phoenix's default list.
      serializer: [
        {Phoenix.Socket.V1.JSONSerializer, "~> 1.0.0"},
        {EngramWeb.MeteredSerializer, "~> 2.0.0"}
      ],
      # Transport-level backstop. CrdtChannel already rejects oversize
      # `crdt_msg` payloads (5 MB decoded ≈ 6.67 MB base64) BEFORE decoding,
      # but that check only covers that one event — every other channel could
      # read an arbitrarily large frame into memory first.
      #
      # Deliberately set ABOVE the channel's b64 ceiling, not equal to it: an
      # oversize crdt_msg should keep hitting the app-level guard and get a
      # clean `frame_too_large` reply, rather than having the socket killed
      # underneath it. This only catches frames past anything the app will
      # ever legitimately accept.
      max_frame_size: 8_000_000
    ],
    longpoll: false,
    # Phoenix 1.8 `authToken`: the credential rides `sec-websocket-protocol`, not
    # the URL, so URL access logs never hold it. `UserSocket.connect/3` still
    # takes the `token` query param from older clients. Top-level only: Phoenix
    # overwrites a `websocket:` level `auth_token` with this value (nil if unset).
    auth_token: true,
    # Phoenix 1.8.19+ decodes each frame over max_parse_heap_size/16 bytes in a
    # worker whose heap is capped at this many words, and CLOSES THE SOCKET if
    # the decode needs more. The cap counts both copies of the heap during a
    # collection, so it must be about twice the terms' size: 7.7 MB of
    # note-sized JSON maps needs 7_000_000 words (ParseHeapLimitTest), above
    # the default of 4_000_000. A base64 CRDT frame is one off-heap binary and
    # needs almost none. Before 1.8.19 there was no cap.
    max_parse_heap_size: 10_000_000,
    drainer: [batch_size: 1_000, batch_interval: 2_000, shutdown: 25_000]

  # Device flow — no auth by necessity: the plugin has no token until the
  # flow it is waiting on completes, so it cannot use UserSocket. Join is
  # gated per-topic on a real, pending device_code. See EngramWeb.DeviceSocket.
  socket "/socket/device", EngramWeb.DeviceSocket,
    websocket: [
      check_origin: {__MODULE__, :check_origin, []},
      # The frame meter, and a cap on the whole message. V1 kept so old
      # clients still negotiate, matching Phoenix's default list.
      serializer: [
        {EngramWeb.SmallMessageSerializer.V1, "~> 1.0.0"},
        {EngramWeb.SmallMessageSerializer, "~> 2.0.0"}
      ],
      # Phoenix defaults to :infinity. This socket is reachable WITHOUT a
      # token, and the frame is buffered before join/3 ever runs, so the
      # default would let anyone stream unbounded bytes into memory pre-auth.
      # Join payloads are `%{}` and nothing is ever sent up.
      max_frame_size: EngramWeb.SmallMessageSerializer.max_bytes()
    ],
    longpoll: false

  # Origin-allowlist probe — no auth, no channels. Reuses the same
  # check_origin MFA as the main socket so the smoke validates the
  # exact allowlist used by UserSocket. See EngramWeb.OriginProbeSocket
  # moduledoc and engram-infra ops/post-apply-smoke/ws.sh.
  socket "/socket/origin-probe", EngramWeb.OriginProbeSocket,
    websocket: [
      check_origin: {__MODULE__, :check_origin, []},
      # No token here either, and nothing is ever sent up.
      serializer: [
        {EngramWeb.SmallMessageSerializer.V1, "~> 1.0.0"},
        {EngramWeb.SmallMessageSerializer, "~> 2.0.0"}
      ],
      max_frame_size: EngramWeb.SmallMessageSerializer.max_bytes()
    ],
    longpoll: false

  @doc false
  # Phoenix.Socket.Transport invokes this MFA with `URI.parse(origin)`, so we must
  # normalize the URI back to a `scheme://host[:port]` string before comparing
  # against the configured allowlist.
  def check_origin(origin) do
    case Application.get_env(:engram, :websocket_check_origin, false) do
      false -> true
      list when is_list(list) -> normalize_origin(origin) in list
      _ -> false
    end
  end

  defp normalize_origin(%URI{scheme: nil}), do: nil

  defp normalize_origin(%URI{scheme: scheme, host: host, port: port}) do
    default = URI.default_port(scheme)
    port_part = if is_nil(port) or port == default, do: "", else: ":#{port}"
    "#{scheme}://#{host}#{port_part}"
  end

  defp normalize_origin(origin) when is_binary(origin), do: origin

  # RequestId runs FIRST so request_id is attached to every response —
  # including 404/410 rejections from HostRewrite — for log correlation.
  plug Plug.RequestId
  # Drain hygiene: during graceful shutdown every response tells the client to
  # drop the keep-alive connection (see EngramWeb.Plugs.DrainConnClose).
  plug EngramWeb.Plugs.DrainConnClose

  # Tidewave MCP (dev only) — runtime introspection of the running app
  # for AI tooling (project_eval, DB queries, logs) at /tidewave/mcp.
  # Mounted BEFORE HostRewrite so the dev endpoint is never subject to
  # saas-only host rejection (e.g. when running `make saas-dev`).
  # `code_reloading?` is true only in :dev and is evaluated at compile
  # time, so the `Tidewave` module (an `only: :dev` dep, absent in
  # prod/test) is never referenced outside dev — same pattern as the
  # `Phoenix.CodeReloader` guard below.
  #
  # toolbar: false keeps the MCP endpoint but stops Tidewave injecting its
  # in-page toolbar (scripts fetched from tidewave.ai) into every HTML response.
  # That injection cost ~2.5s of main-thread time under mobile throttling and
  # skewed every dev-server measurement, including the Lighthouse e2e spec,
  # which runs against this dev endpoint.
  if code_reloading? do
    plug Tidewave, toolbar: false
  end

  # HostRewrite runs BEFORE Plug.Static so saas-only host rejection (410
  # Gone on app.engram.page after the saas-only cutover) covers static
  # assets too — otherwise `app.engram.page/favicon.ico` and
  # `app.engram.page/assets/*.js` would be served by Plug.Static and
  # leak stale bundles past the rewrite contract. The plug itself reads
  # `Application.get_env(:engram, :host_rewrite, [])` at request time
  # (NOT compile time) so the runtime env flag actually takes effect on
  # a saas release and tests can mutate it via `Application.put_env`.
  # When unset (default), the plug is a strict no-op — selfhost releases
  # never touch the rewrite path.
  plug EngramWeb.Plugs.HostRewrite

  # Serve SPA hashed assets at "/assets/*" from priv/static/app/assets.
  # Vite outputs hashed filenames so these can be served with long-lived
  # cache headers (handled by Plug.Static's default).
  plug Plug.Static,
    at: "/assets",
    from: {:engram, "priv/static/app/assets"},
    gzip: not code_reloading?

  # Serve top-level static files (favicon, robots) from priv/static.
  plug Plug.Static,
    at: "/",
    from: :engram,
    gzip: not code_reloading?,
    only: EngramWeb.static_paths(),
    raise_on_missing_only: code_reloading?

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :engram
  end

  # `log: false` suppresses Phoenix.Logger's default request log emission,
  # which interpolates conn.method + conn.request_path into the message body
  # (past the metadata-only RedactFilter). EngramWeb.RequestLogger replaces
  # it with a structured equivalent that routes the path through metadata.
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: false

  # Request body limits live in `EngramWeb.BodyLimits`: 1 MB parsed here for
  # every route, 11 MB for the authenticated API pipeline, parsed there after
  # auth. `pass: ["*/*"]` leaves `application/octet-stream` unread, so the raw
  # attachment upload reads its own body under `max_body_bytes/0` (#1877).

  @doc "Largest request body any route will read, parsed or raw (authenticated only)."
  defdelegate max_body_bytes, to: EngramWeb.BodyLimits, as: :max_bytes

  @doc "Socket read options for every request-body read."
  def body_read_opts,
    do: [
      read_length: EngramWeb.BodyLimits.read_length(),
      read_timeout: Application.get_env(:engram, :body_read_timeout, 15_000)
    ]

  @parser_opts EngramWeb.BodyLimits.public_parser_opts()

  # Routes on the authenticated API pipeline keep their body for that
  # pipeline to parse after auth; the two parsers below skip them.
  plug EngramWeb.Plugs.DeferAuthedBody, EngramWeb.Router
  # POST /api/mcp only: same parser, but an unparseable body is answered in
  # JSON-RPC rather than raised (#1974). The parser below then sees the body
  # already parsed and only merges params.
  plug EngramWeb.Plugs.McpBodyParser, @parser_opts
  # Plug.Parsers that also logs and span-tags a too-large body (status and
  # body unchanged); without it that 413 has no request line at all.
  plug EngramWeb.Plugs.BodyParser, @parser_opts

  # Sentry context: attaches conn metadata (request_id, method, route,
  # status) to any exception reported by PlugCapture above. Placed after
  # Plug.Parsers so the parsed body would be available — but bodies are
  # explicitly NOT shipped (notes/attachments may contain anything
  # sensitive). Cookies are stripped for the same reason; the default
  # header scrubber already drops auth + cookie.
  plug Sentry.PlugContext,
    body_scrubber: nil,
    cookie_scrubber: nil

  plug :mark_head
  plug Plug.Head
  plug EngramWeb.Plugs.CORS
  plug EngramWeb.Plugs.RetryAfter
  # Clears the previous keep-alive request's DB statement bound; the router's
  # scopes set this request's (EngramWeb.Plugs.StatementTimeout).
  plug EngramWeb.Plugs.StatementTimeout, :reset
  # Drains a body the route left unread, after the response (raw uploads).
  plug EngramWeb.Plugs.SettleUnreadBody, EngramWeb.Router

  # Plug.Head rewrites HEAD to GET; this keeps the original verb readable
  # (`head_request?/1`) for a route that can skip producing a body it would
  # throw away.
  @doc false
  def mark_head(%Plug.Conn{method: "HEAD"} = conn, _opts),
    do: Plug.Conn.put_private(conn, :engram_head_request, true)

  def mark_head(conn, _opts), do: conn

  @doc "Whether the request was a HEAD before `Plug.Head` rewrote it."
  @spec head_request?(Plug.Conn.t()) :: boolean()
  def head_request?(conn), do: conn.private[:engram_head_request] == true

  # Runs before socket dispatch, the first plug, so a plug can't do this.
  # Defined last so the `.sobelow-skips` socket line numbers stay put.
  def call(conn, opts) do
    case EngramWeb.SocketAuthHeader.refuse_malformed(conn) do
      %Plug.Conn{halted: true} = refused -> refused
      conn -> super(conn, opts)
    end
  end
end
