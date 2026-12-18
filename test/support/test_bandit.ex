defmodule EngramWeb.TestBandit do
  @moduledoc """
  Starts a real Bandit on a free loopback port under the test supervisor, for
  tests that need what only a real server does (compression, body read
  timeouts, the WebSocket transport). `Phoenix.ConnTest` skips Bandit.
  """

  @doc """
  Starts Bandit serving `opts[:plug]` (default `EngramWeb.Endpoint`) and
  returns its port. Other `opts` (such as `:http_options`) go to Bandit.
  """
  @spec start!(keyword()) :: :inet.port_number()
  def start!(opts \\ []) do
    opts =
      Keyword.merge([plug: EngramWeb.Endpoint, port: 0, ip: :loopback, startup_log: false], opts)

    pid = ExUnit.Callbacks.start_supervised!({Bandit, opts}, id: make_ref())
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    port
  end
end
