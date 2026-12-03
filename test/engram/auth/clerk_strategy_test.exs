defmodule Engram.Auth.ClerkStrategyTest do
  # Mutates app env and starts the named strategy: not async.
  use Engram.DataCase, async: false

  alias Engram.Auth.ClerkToken
  alias Engram.ClerkHelpers

  # Clerk signs with RS256 only. A JWKS key that advertises another alg (a
  # poisoned or misconfigured JWKS) must not widen what we accept.
  setup do
    {_bypass, url} = ClerkHelpers.start_jwks_server("RS384")

    for {key, val} <- [
          clerk_jwks_url: url,
          clerk_issuer: ClerkHelpers.issuer(),
          clerk_authorized_parties: []
        ] do
      prev = Application.fetch_env(:engram, key)
      Application.put_env(:engram, key, val)

      on_exit(fn ->
        case prev do
          {:ok, v} -> Application.put_env(:engram, key, v)
          :error -> Application.delete_env(:engram, key)
        end
      end)
    end

    start_supervised!({Engram.Auth.ClerkStrategy, time_interval: 60_000, first_fetch_sync: true})
    :ok
  end

  test "a token signed with an alg other than RS256 is rejected, whatever the JWKS says" do
    token = ClerkHelpers.sign_clerk_jwt(ClerkHelpers.clerk_claims("clerk_alg"), "RS384")
    assert {:error, _} = ClerkToken.verify_clerk_jwt(token)
  end

  test "an RS256 token still verifies against that key" do
    token = ClerkHelpers.sign_clerk_jwt(ClerkHelpers.clerk_claims("clerk_alg_ok"))
    assert {:ok, %{"sub" => "clerk_alg_ok"}} = ClerkToken.verify_clerk_jwt(token)
  end
end
