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
    canonical = EngramWeb.Endpoint.url()

    with opts when is_list(opts) <- Application.get_env(:engram, :host_rewrite),
         host when is_binary(host) and host != "" <- opts[:api_host] do
      "#{URI.parse(canonical).scheme}://#{host}"
    else
      _ -> canonical
    end
  end
end
