defmodule EngramWeb.Plugs.DeferAuthedBody do
  @moduledoc """
  Marks a request whose route runs the authenticated API pipeline
  (`:authed_api`) so the endpoint's body parsers leave its body unread.
  `:authed_api` parses it after `EngramWeb.Plugs.Auth`, up to
  `EngramWeb.BodyLimits.max_bytes/0`; every other route is parsed in the
  endpoint up to `EngramWeb.BodyLimits.public_bytes/0`. See
  `EngramWeb.BodyLimits`.

  The route is looked up with the router's own matcher, so the decision
  follows the router: a route added under `:authed_api` is deferred with no
  list to maintain. An unmatched path (a 404) is parsed at the public limit.

  Runs in the endpoint after `HostRewrite`, so the MCP host's `/` is already
  `/api/mcp`.
  """

  @behaviour Plug

  import Plug.Conn

  @flag :engram_body_after_auth

  @impl true
  def init(router), do: router

  @impl true
  def call(conn, router) do
    case Phoenix.Router.route_info(router, conn.method, conn.path_info, conn.host) do
      %{pipe_through: pipe_through} when is_list(pipe_through) ->
        if :authed_api in pipe_through, do: put_private(conn, @flag, true), else: conn

      _ ->
        conn
    end
  end

  @doc "Whether this request's body is parsed after auth."
  @spec deferred?(Plug.Conn.t()) :: boolean()
  def deferred?(%Plug.Conn{private: private}), do: Map.get(private, @flag, false)
end
