defmodule EngramWeb.BodyLimits do
  @moduledoc """
  The one source of truth for how much request body the app reads, and when.

    * `public_bytes/0` (1 MB): every route parses JSON, urlencoded and
      multipart bodies up to this in the endpoint, before routing, auth or any
      rate limit. Every unauthenticated route (webhooks, OAuth, device flow,
      local auth, telemetry) and every account route fits well inside it.
    * `max_bytes/0` (11 MB): the ceiling for the authenticated API pipeline
      (`:authed_api`: note writes, batches, MCP, attachments). Those routes
      skip the endpoint parse (`EngramWeb.Plugs.DeferAuthedBody`) and parse
      after `EngramWeb.Plugs.Auth` and the verified rate limit instead, so a
      caller must hold a valid credential before the app decodes a large
      body. Raw `application/octet-stream` attachment bodies are never
      parsed; the upload reads them itself under this same ceiling.

  Each parse also has a limit on JSON values (every value and object key
  counts), because decode cost follows the count, not the bytes: 20,000 before
  auth and 100,000 after. Real bodies carry their bytes in a few long strings,
  and the batch endpoints cap at 500 items. Past it the answer is a 400.

  Before this split every body up to 11 MB was decoded for anyone, on any
  path, before auth.
  """

  @public_bytes 1_000_000
  @max_bytes 11_000_000

  @public_json_values 20_000
  @max_json_values 100_000

  # Bandit's HTTP/1 body read is a passive recv of `read_length` bytes under a
  # single `read_timeout` (Bandit.HTTP1.Socket.read_exactly!/5, bandit 1.12.5),
  # so the timeout bounds the time to receive a whole `read_length`, not the
  # time between bytes. At Plug's 1 MB default with the 15 s timeout, an uplink
  # under ~70 KB/s could never send a body over 1 MB. At 64 KB the floor is
  # ~4 KB/s, while a client that stops sending still times out in 15 s.
  @read_length 65_536

  @doc "Largest body parsed before auth, on any route."
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Engram.Jobs.retention_seconds/0`).
  def public_bytes, do: @public_bytes

  @doc "Largest request body any route will read, parsed or raw (authenticated only)."
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Engram.Jobs.retention_seconds/0`).
  def max_bytes, do: @max_bytes

  @doc "Bytes per socket read of a request body."
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Engram.Jobs.retention_seconds/0`).
  def read_length, do: @read_length

  @doc "Parser options for the endpoint mount: `public_bytes/0`, for any caller."
  @spec public_parser_opts() :: keyword()
  def public_parser_opts, do: parser_opts(@public_bytes, @public_json_values)

  @doc """
  Parser options for the `:authed_api` mount: `max_bytes/0`, marked to parse
  the bodies `EngramWeb.Plugs.DeferAuthedBody` deferred.
  """
  @spec authed_parser_opts() :: keyword()
  def authed_parser_opts, do: parser_opts(@max_bytes, @max_json_values) ++ [after_auth: true]

  @doc """
  Parser options for `EngramWeb.Plugs.ClientLogsThrottle`: a deferred body,
  but parsed before the rate limit and auth, so the public value limit.
  """
  @spec client_logs_parser_opts() :: keyword()
  def client_logs_parser_opts,
    do: parser_opts(@max_bytes, @public_json_values) ++ [after_auth: true]

  # `pass: ["*/*"]` leaves `application/octet-stream` unread for the raw
  # attachment upload.
  defp parser_opts(length, max_json_values) do
    [
      parsers: [:urlencoded, :multipart, :json],
      pass: ["*/*"],
      body_reader: {EngramWeb.Plugs.CacheRawBody, :read_body, []},
      json_decoder: {EngramWeb.BodyJSON, :decode!, [max_json_values]},
      length: length,
      read_length: @read_length
    ]
  end
end
