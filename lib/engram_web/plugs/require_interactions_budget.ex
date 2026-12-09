defmodule EngramWeb.Plugs.RequireInteractionsBudget do
  @moduledoc """
  `interactions_per_day` for REST: every vault-scoped request made with a
  personal API key spends one unit (`Engram.Interactions`), the same bucket
  MCP `tools/call` spends from.

  Only API-key requests count, and not the Obsidian plugin's (it may sync with
  an API key; see the `plugin_version` clause). The web app (Clerk session),
  the plugin's device-flow token and OAuth MCP tokens carry no
  `:current_api_key`, so sync and the UI are never metered here
  (`EngramWeb.RequestMeta.surface/1` is the credential-to-surface rule). MCP is gated in `McpController` per tool call and
  its route does not pass through this plug, so an API key used for MCP is not
  charged twice. Account, billing and API-key management routes are outside the
  vault scope on purpose: a capped user must still reach the upgrade page.

  Refusal is the standard 402 `limit_exceeded` (`EngramWeb.LimitResponse`), with
  `limit_key: "interactions_per_day"` and the upgrade URL. Unlimited tiers and
  self-host never touch the limiter.
  """

  alias EngramWeb.LimitResponse

  def init(opts), do: opts

  def call(%Plug.Conn{assigns: assigns} = conn, _opts)
      when not is_map_key(assigns, :current_api_key),
      do: conn

  # The Obsidian plugin syncing with an API key ("authenticate with a token",
  # offered on every plan). `RequirePluginVersion` (in `:authed_api`, before
  # this plug) assigns the reported `X-Plugin-Version`, which every plugin
  # request carries. Metering it would 402 a Free user's sync after 60
  # requests. The header is client-asserted, so this is not a security
  # boundary, but neither is the credential split: a device-flow token
  # already reaches every one of these routes unmetered.
  def call(%Plug.Conn{assigns: %{plugin_version: v}} = conn, _opts) when is_binary(v),
    do: conn

  def call(%Plug.Conn{assigns: %{current_user: user}} = conn, _opts) do
    case Engram.Interactions.charge(user, "api") do
      :ok ->
        conn

      {:error, :interactions_exceeded, cap} ->
        LimitResponse.halt(conn, "interactions_per_day_exceeded", :interactions_per_day, cap, cap)
    end
  end
end
