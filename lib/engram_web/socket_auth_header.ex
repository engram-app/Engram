defmodule EngramWeb.SocketAuthHeader do
  @moduledoc """
  Refuses a `/socket` upgrade whose `authToken` subprotocol entry is not
  valid unpadded base64, before Phoenix reads it.

  Phoenix 1.8 decodes that entry with a raising decoder during socket
  dispatch, so a malformed value would be a 500 and an error report on every
  such request instead of a plain 403. Runs from `EngramWeb.Endpoint.call/2`,
  because socket dispatch is the endpoint's first plug.
  """

  import Plug.Conn

  # phoenix.js `AUTH_TOKEN_PREFIX`, matched by `Phoenix.Transports.WebSocket`.
  @prefix "base64url.bearer.phx."

  @spec refuse_malformed(Plug.Conn.t()) :: Plug.Conn.t()
  def refuse_malformed(%Plug.Conn{path_info: ["socket", "websocket"]} = conn) do
    if malformed?(get_req_header(conn, "sec-websocket-protocol")) do
      conn |> send_resp(403, "") |> halt()
    else
      conn
    end
  end

  def refuse_malformed(conn), do: conn

  # Phoenix reads only the first header value; so does this.
  defp malformed?([header | _]) do
    header
    |> Plug.Conn.Utils.list()
    |> Enum.any?(fn
      @prefix <> encoded -> Base.decode64(encoded, padding: false) == :error
      _ -> false
    end)
  end

  defp malformed?([]), do: false
end
