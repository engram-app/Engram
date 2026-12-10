defmodule Engram.Auth.Clerk.Api do
  @moduledoc """
  Behaviour over the Clerk Backend API. Used by webhook handlers when we
  need to revoke a Clerk user (e.g. multi-account farming dup-detect).
  Real implementation in `Engram.Auth.Clerk.HttpApi`; tests use a Mox.
  """

  @doc """
  The user's primary email address when Clerk has verified it
  (`GET /v1/users/{id}`, read by `Engram.Auth.Clerk.UserPayload`).
  """
  @callback verified_primary_email(clerk_user_id :: String.t()) ::
              {:ok, String.t()} | {:error, term()}

  @callback delete_user(clerk_user_id :: String.t()) ::
              :ok | {:error, term()}

  @doc """
  The user's newest session activity, country level only (no IP, no city):
  `{:ok, %{country: "US" | nil, device_type: "mobile" | "desktop" | ... | nil}}`,
  or `{:ok, nil}` when Clerk has no session for them.
  """
  @callback latest_activity(clerk_user_id :: String.t()) ::
              {:ok, %{country: String.t() | nil, device_type: String.t() | nil} | nil}
              | {:error, term()}

  @doc "The configured implementation (`Engram.Auth.Clerk.HttpApi`; a Mox in tests)."
  @spec impl() :: module()
  def impl, do: Application.get_env(:engram, :clerk_api, Engram.Auth.Clerk.HttpApi)
end
