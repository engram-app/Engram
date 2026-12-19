defmodule EngramWeb.OriginMatch do
  @moduledoc """
  The one matcher for per-deployment origin allowlists set from env
  (`MCP_GATEWAY_ORIGINS` in `Plugs.McpOriginGuard`, `MCP_APP_ORIGINS` in
  `Plugs.CORS`).

  An entry is an exact origin (`https://smithery.ai`) or a subdomain wildcard
  (`https://*.run.tools`), which matches any subdomain but not the apex and
  only under the entry's scheme. The opaque origin `null` (a sandboxed iframe
  without `allow-same-origin`, a `file:` page) never matches, even when an
  entry spells it: every such page shares that one value, so allowing it
  would allow all of them.
  """

  @doc "Whether `origin` matches any entry in `entries`."
  @spec match?([String.t()], String.t() | nil) :: boolean()
  def match?(_entries, nil), do: false
  def match?(_entries, "null"), do: false
  def match?(entries, origin) when is_binary(origin), do: Enum.any?(entries, &entry?(&1, origin))

  defp entry?(entry, origin) do
    case String.split(entry, "://*.", parts: 2) do
      [scheme, domain] ->
        String.starts_with?(origin, scheme <> "://") and String.ends_with?(origin, "." <> domain)

      [_exact] ->
        origin == entry
    end
  end
end
