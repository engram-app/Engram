defmodule EngramWeb.ApiUrlTest do
  @moduledoc """
  The API origin, and the base a browser client joins `/api` paths onto
  (`frontend/src/api/base.ts` `joinApiUrl` strips `/api`, which only the
  dedicated API host's rewrite adds back).
  """
  use ExUnit.Case, async: false

  alias EngramWeb.ApiUrl

  setup do
    previous = Application.fetch_env(:engram, :host_rewrite)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:engram, :host_rewrite, v)
        :error -> Application.delete_env(:engram, :host_rewrite)
      end
    end)

    :ok
  end

  test "without host rewrite: the endpoint origin, and the client base keeps /api" do
    Application.delete_env(:engram, :host_rewrite)
    assert ApiUrl.base() == EngramWeb.Endpoint.url()
    assert ApiUrl.client_base() == EngramWeb.Endpoint.url() <> "/api"
  end

  test "with the dedicated API host: its origin for both" do
    Application.put_env(:engram, :host_rewrite, api_host: "api.engram.page")
    scheme = URI.parse(EngramWeb.Endpoint.url()).scheme
    assert ApiUrl.base() == "#{scheme}://api.engram.page"
    assert ApiUrl.client_base() == ApiUrl.base()
  end
end
