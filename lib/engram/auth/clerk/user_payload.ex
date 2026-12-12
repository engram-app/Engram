defmodule Engram.Auth.Clerk.UserPayload do
  @moduledoc """
  Reads a Clerk user object. The `user.*` webhook `data` and the Backend API's
  `GET /v1/users/{id}` body share this shape, so both read it here.
  """

  @doc """
  The user's primary email address, only when Clerk has verified it.

  No fallback to the first address: this address can link a row with no
  external_id (legacy / pre-Clerk) and replace a user's email, and a Clerk
  user made through the Backend API or some OAuth providers can carry an
  email nobody proved they own.
  """
  @spec verified_primary_email(term()) :: {:ok, String.t()} | {:error, :no_verified_primary_email}
  def verified_primary_email(%{"primary_email_address_id" => pid, "email_addresses" => addrs})
      when is_binary(pid) and is_list(addrs) do
    case Enum.find(addrs, &(&1["id"] == pid)) do
      %{"email_address" => email, "verification" => %{"status" => "verified"}}
      when is_binary(email) ->
        {:ok, email}

      _ ->
        {:error, :no_verified_primary_email}
    end
  end

  def verified_primary_email(_), do: {:error, :no_verified_primary_email}
end
