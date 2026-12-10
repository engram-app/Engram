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
      # Phoenix 1.8 `authToken`: the client sends its credential in the
      # `sec-websocket-protocol` header instead of the URL, so it never lands
      # in an access log that records URLs. `UserSocket.connect/3` prefers it
      # and still accepts the `token` query param from older clients.
      auth_token: true,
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
    drainer: [batch_size: 1_000, batch_interval: 2_000, shutdown: 25_000]

  # Device flow — no auth by necessity: the plugin has no token until the
  # flow it is waiting on completes, so it cannot use UserSocket. Join is
  # gated per-topic on a real, pending device_code. See EngramWeb.DeviceSocket.
  socket "/socket/device", EngramWeb.DeviceSocket,
    websocket: [
      check_origin: {__MODULE__, :check_origin, []},
      # Frame meter (message rate + wire bytes). V1 kept so old clients still
      # negotiate, matching Phoenix's default list.
      serializer: [
        {Phoenix.Socket.V1.JSONSerializer, "~> 1.0.0"},
        {EngramWeb.MeteredSerializer, "~> 2.0.0"}
      ],
      # Phoenix defaults to :infinity. This is the only socket reachable
      # WITHOUT a token, and the frame is buffered before join/3 ever runs,
      # so the default would let anyone stream unbounded bytes into memory
      # pre-auth. Join payloads are `%{}` and nothing is ever sent up.
      max_frame_size: 64_000
    ],
    longpoll: false

  # Origin-allowlist probe — no auth, no channels. Reuses the same
  # check_origin MFA as the main socket so the smoke validates the
  # exact allowlist used by UserSocket. See EngramWeb.OriginProbeSocket
  # moduledoc and engram-infra ops/post-apply-smoke/ws.sh.
  socket "/socket/origin-probe", EngramWeb.OriginProbeSocket,
    websocket: [
      check_origin: {__MODULE__, :check_origin, []}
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

  # Request body ceiling. `pass: ["*/*"]` leaves `application/octet-stream`
  # unread, so the raw attachment upload reads its own body and applies this
  # same ceiling via `max_body_bytes/0` (#1877).
  @max_body_bytes 11_000_000

  @doc "Largest request body any route will read, parsed or raw."
  def max_body_bytes, do: @max_body_bytes

  # Bandit's HTTP/1 body read is a passive recv of `read_length` bytes under a
  # single `read_timeout` (Bandit.HTTP1.Socket.read_exactly!/5, bandit 1.12.5),
  # so the timeout bounds the time to receive a whole `read_length`, not the
  # time between bytes. At Plug's 1 MB default with the 15 s timeout, an uplink
  # under ~70 KB/s could never send a body over 1 MB. At 64 KB the floor is
  # ~4 KB/s, while a client that stops sending still times out in 15 s.
  @body_read_length 65_536

  @doc "Socket read options for every request-body read."
  def body_read_opts,
    do: [
      read_length: @body_read_length,
      read_timeout: Application.get_env(:engram, :body_read_timeout, 15_000)
    ]

  @parser_opts [
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    body_reader: {EngramWeb.Plugs.CacheRawBody, :read_body, []},
    json_decoder: Phoenix.json_library(),
    length: @max_body_bytes,
    read_length: @body_read_length
  ]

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
end
