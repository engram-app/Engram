defmodule Engram.Auth.Providers.Clerk do
  @moduledoc """
  Clerk auth provider — verifies RS256 JWTs via JWKS public keys.
  Used in SaaS deployment. Credentials-based auth is not supported.
  """

  @behaviour Engram.Auth.Provider

  @impl true
  def verify_token(token) do
    token
    |> Engram.Auth.ClerkToken.verify_clerk_jwt()
    |> Engram.Auth.Providers.Claims.to_identity()
  end

  @impl true
  def authenticate_credentials(_email, _password), do: {:error, :not_supported}

  @impl true
  def register_user(_email, _password, _opts), do: {:error, :not_supported}

  @impl true
  def supports_credentials?, do: false

  @impl true
  def resolve_user(%{external_id: external_id} = identity) do
    attrs = Map.take(identity, [:email, :email_verified])

    case Engram.Accounts.find_or_create_by_external_id(external_id, attrs) do
      {:error, :email_unverified} = refused when is_nil(identity.email_verified) ->
        # The session token says nothing about verification (the prod
        # template carries `email` only), so ask Clerk. Only this branch pays
        # the call: an unbound row with this email, once per account.
        if clerk_vouches?(external_id, identity.email),
          do:
            Engram.Accounts.find_or_create_by_external_id(external_id, %{
              attrs
              | email_verified: true
            }),
          else: refused

      result ->
        result
    end
  end

  defp clerk_vouches?(external_id, email) do
    case Engram.Auth.Clerk.Api.impl().verified_primary_email(external_id) do
      {:ok, verified} -> String.downcase(verified) == String.downcase(email)
      {:error, _} -> false
    end
  end
end
