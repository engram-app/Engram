defmodule EngramWeb.ApiUrl do
  @moduledoc """
  The origin clients call the REST API on. On SaaS with host rewrite that is
  the dedicated API host (`api.engram.page`, where `HostRewrite` adds the
  `/api` prefix back); otherwise this endpoint's own URL (self-host serves
  everything from one origin). The twin of `EngramWeb.FrontendUrl` for the
  API side: MCP upload instructions and the upload widget's CSP
  `connectDomains` both read it.
  """

  @spec base() :: String.t()
  def base do
    case api_host() do
      nil -> EngramWeb.Endpoint.url()
      host -> "#{URI.parse(EngramWeb.Endpoint.url()).scheme}://#{host}"
    end
  end

  @doc """
  The base a browser client sets as its `apiBase` (`frontend/src/api/base.ts`).
  Its `joinApiUrl` drops the `/api` prefix, which only the dedicated API
  host's `HostRewrite` adds back; elsewhere the prefix stays in the base.
  """
  @spec client_base() :: String.t()
  def client_base, do: if(api_host(), do: base(), else: base() <> "/api")

  defp api_host do
    with opts when is_list(opts) <- Application.get_env(:engram, :host_rewrite),
         host when is_binary(host) and host != "" <- opts[:api_host] do
      host
    else
      _ -> nil
    end
  end
end
