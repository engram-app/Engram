defmodule Engram.Token do
  @moduledoc """
  Joken JWT config for Engram-issued access tokens.

  Defines the `iss`/`aud` required-claim hooks and the access-token lifetime
  used by both the JWT `exp` claim and the `expires_in` response field.
  """

  use Joken.Config

  # Single source of truth for the default access-token lifetime. Used both as the JWT
  # `exp` claim duration and as the `expires_in` field returned to clients —
  # keeping these in sync is required for clients to refresh on time.
  @ttl_seconds 15 * 60

  add_hook(Joken.Hooks.RequiredClaims, ["iss", "aud"])

  # RFC 8707 / MCP 2025-11-25 "Token Handling": an OAuth access token names the
  # MCP server as its audience, so it can be refused everywhere else (#1977).
  # Device-flow and session tokens keep the legacy `engram`.
  @mcp_audience "engram:mcp"

  @doc "The `aud` of access tokens minted at `/oauth/token`."
  def mcp_audience, do: @mcp_audience

  # Meta's Muse refuses an MCP server whose access tokens live under an hour,
  # refresh token or not. Longer is safe here because `exp` is not what ends
  # access: every request resolves the grant (`Engram.OAuth.expand_claims/1`),
  # so a revoke or a narrowed grant applies at once.
  @mcp_ttl_seconds 90 * 60

  @doc "Lifetime in seconds of device-flow and session access tokens."
  def ttl_seconds, do: @ttl_seconds

  @doc "Lifetime in seconds of access tokens minted at `/oauth/token`."
  def mcp_ttl_seconds, do: @mcp_ttl_seconds

  @doc "The claims that make an access token an MCP one: its audience and `exp`."
  def mcp_claims do
    %{"aud" => @mcp_audience, "exp" => Joken.current_time() + @mcp_ttl_seconds}
  end

  @impl true
  def token_config do
    # skip: [:iss, :aud] prevents Joken from auto-generating default iss/aud claims
    # that would conflict with our explicit add_claim registrations below.
    # Without skip, Joken would try to register its own iss/aud generators and the
    # duplicate key definitions would raise a runtime error.
    default_claims(default_exp: @ttl_seconds, skip: [:iss, :aud])
    |> add_claim("iss", fn -> "engram" end, &(&1 == "engram"))
    |> add_claim("aud", fn -> "engram" end, &(&1 in ["engram", @mcp_audience]))
  end
end
