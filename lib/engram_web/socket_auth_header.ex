defmodule EngramWeb.SocketAuthHeader do
  @moduledoc """
  Refuses a `/socket` upgrade whose `sec-websocket-protocol` header can't
  negotiate `phoenix`, before Phoenix sees it.

  With `auth_token: true`, Phoenix answers such a header with a 403 and a
  `Logger.error` that inspects the raw header, so anyone can write an error
  line per request, and a header with two `authToken` entries (which Phoenix
  leaves in place) puts the token in that line. This sends the same 403
  without the log.

  Phoenix itself still decodes the `authToken` entry: a malformed one is its
  clean 400, so it is not checked again here. Runs from
  `EngramWeb.Endpoint.call/2`, because socket dispatch is the endpoint's
  first plug.
  """

  import Plug.Conn

  # phoenix.js `AUTH_TOKEN_PREFIX`, matched by `Phoenix.Transports.WebSocket`.
  @prefix "base64url.bearer.phx."

  # The only subprotocol `/socket` offers: Phoenix adds it for `auth_token`.
  @subprotocol "phoenix"

  @spec refuse_malformed(Plug.Conn.t()) :: Plug.Conn.t()
  def refuse_malformed(%Plug.Conn{path_info: ["socket", "websocket"]} = conn) do
    if unnegotiable?(get_req_header(conn, "sec-websocket-protocol")) do
      conn |> send_resp(403, "") |> halt()
    else
      conn
    end
  end

  def refuse_malformed(conn), do: conn

  # Mirrors `Phoenix.Transports.WebSocket`: it reads only the first header
  # value, strips a single token entry (dropping the header when nothing is
  # left) and otherwise checks every entry.
  defp unnegotiable?([header | _]) do
    case header |> Plug.Conn.Utils.list() |> Enum.split_with(&String.starts_with?(&1, @prefix)) do
      {[_token], []} -> false
      {_tokens, rest} -> @subprotocol not in rest
    end
  end

  defp unnegotiable?([]), do: false
end
