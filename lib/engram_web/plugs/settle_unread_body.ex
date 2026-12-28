defmodule EngramWeb.Plugs.SettleUnreadBody do
  @moduledoc """
  Wraps the router so a request body nobody read is drained after the
  response, wherever the refusal came from (Auth 401, rate limiter 429,
  VaultPlug 404, a controller 415, ...).

  Plug.Parsers leaves `application/octet-stream` unread (`pass: ["*/*"]`), so
  every refusal on the raw attachment upload answers with the body still on
  the socket. A bare Bandit (self-host, no buffering proxy) drains at most
  8 MB after responding and closes on more, so a client could see a reset
  instead of the status. Draining here, bounded by the endpoint body ceiling,
  covers the whole pipeline once instead of at every refusal site.

  It runs AFTER the router returns because a before_send hook cannot do it:
  Plug.Conn.send_resp/1 hands the adapter the pre-callback state, so a read
  inside the hook is lost and Bandit would re-read a stale socket state.

  Considered and rejected: reading the raw body before auth, as Plug.Parsers
  does for JSON. It would buffer up to the ceiling per unauthenticated request
  and bypass the plan's per-file read cap; draining discards it in 64 KB reads.

  A declared length past the ceiling is never drained: the response is marked
  `connection: close` (HTTP/1; illegal in HTTP/2, RFC 9113 8.2.2) before
  routing, so every refusal on it closes instead.

  Only HTTP/1 is drained. Bandit HTTP/2 resets an unread stream with
  RST_STREAM(NO_ERROR) right after the response, which is the correct outcome
  and costs the client nothing (the connection stays up). Draining it instead
  let a client trickling a byte every few seconds hold the stream for weeks,
  since every read made progress and the 15 s read timeout never fired.
  """

  @behaviour Plug

  import Plug.Conn

  # Wall-clock cap on the drain. 30 s carries the 11 MB ceiling at ~3 Mbit/s,
  # a slow but honest uplink. Past it Bandit's own cleanup (8 MB, 15 s per read)
  # takes over exactly as it would without this plug, so a slow client can hold
  # the connection at most 30 s longer than bare Bandit allows. The check runs
  # between reads of one `read_length` (64 KB) each, so it is never stuck
  # behind more than one read timeout.
  @drain_ms 30_000

  # Bandit's post-response cleanup reads up to this much more on its own
  # (Bandit.HTTP1.Socket.ensure_completed/1, read_data default length).
  @bandit_drain 8_000_000

  @impl true
  def init(router), do: {router, router.init([])}

  @impl true
  def call(conn, {router, router_opts}) do
    conn
    |> mark_oversized()
    |> router.call(router_opts)
    |> settle()
  end

  @doc """
  Marks the connection to close after this response, and skips the drain. For
  a body that will not be read (stalled, over the ceiling, read error), and for
  a refusal answered from a rescued `Plug.Parsers` error: that conn predates the
  read, so a drain waits out two 15 s timeouts for bytes already taken off the
  socket.
  """
  def close_after(conn) do
    conn = put_private(conn, :engram_skip_drain, true)

    if get_http_protocol(conn) == :"HTTP/2",
      do: conn,
      else: put_resp_header(conn, "connection", "close")
  end

  @doc """
  Drains an unread HTTP/1 body once the response is sent, for at most
  `drain_ms` of wall-clock time.
  """
  def settle(conn, drain_ms \\ @drain_ms)

  def settle(%Plug.Conn{state: :sent, private: %{engram_skip_drain: true}} = conn, _drain_ms),
    do: conn

  def settle(%Plug.Conn{state: :sent} = conn, drain_ms) do
    if get_http_protocol(conn) in [:"HTTP/1.1", :"HTTP/1.0"] do
      deadline = System.monotonic_time(:millisecond) + drain_ms
      drain(conn, budget(conn), deadline)
    else
      conn
    end
  rescue
    # The response is already sent, so a client that hangs up or stalls during
    # the drain is not a server bug: it is the same socket error Bandit's own
    # post-response cleanup meets and handles quietly. Raising it here instead
    # would surface it through Phoenix and Sentry.PlugCapture as a 500-class
    # crash. Returning the conn hands the socket back to Bandit, which closes it
    # as before. Nothing else is rescued.
    _e in [Bandit.TransportError, Bandit.HTTPError] -> conn
  end

  def settle(conn, _drain_ms), do: conn

  defp mark_oversized(conn) do
    with [value | _] <- get_req_header(conn, "content-length"),
         {n, ""} <- Integer.parse(value),
         true <- n > EngramWeb.Endpoint.max_body_bytes() do
      close_after(conn)
    else
      _ -> conn
    end
  end

  # A declared length is at most the ceiling (mark_oversized skips the rest),
  # so it drains in full. With no declared length (chunked) the size is
  # unknown: take only the share that, with Bandit's own cleanup after it,
  # covers the ceiling. Draining the whole ceiling first left Bandit to read
  # up to 8 MB more of a body that was over the ceiling anyway.
  defp budget(conn) do
    case get_req_header(conn, "content-length") do
      [] -> EngramWeb.Endpoint.max_body_bytes() - @bandit_drain
      _ -> EngramWeb.Endpoint.max_body_bytes()
    end
  end

  defp drain(conn, budget, _deadline) when budget <= 0, do: conn

  defp drain(conn, budget, deadline) do
    opts = EngramWeb.Endpoint.body_read_opts()

    case read_body(conn, [length: min(budget, opts[:read_length])] ++ opts) do
      {:more, discard, conn} ->
        if System.monotonic_time(:millisecond) < deadline,
          do: drain(conn, budget - byte_size(discard), deadline),
          else: conn

      {:ok, _discard, conn} ->
        conn

      {:error, _reason} ->
        conn
    end
  end
end
