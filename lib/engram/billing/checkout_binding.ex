defmodule Engram.Billing.CheckoutBinding do
  @moduledoc """
  Server-side binding between a Paddle checkout and the Engram user who
  opened it.

  `GET /api/billing/config` hands the frontend `custom_data/1`, which the
  overlay passes to `Paddle.Checkout.open(customData: ...)`. Paddle copies it
  onto the subscription, so the first webhook for that subscription carries
  it back. `verify/1` accepts the `user_id` only when `sig` is a token this
  server signed for that same id.

  Checked on the insert path: every `subscription.created` (including
  retries and replays), and any other subscription event whose
  `paddle_subscription_id` no row holds yet. Other events for a stored
  subscription match by `paddle_subscription_id` and need no token.

  Recovery for a subscription left unbound: a replay resends the original
  payload, so it cannot add a token. Mint fresh data with `custom_data/1`
  in a release shell and PATCH it onto the Paddle subscription
  (see `docs/context/paddle-integration.md`).

  Rotating `SECRET_KEY_BASE`: the SPA fetches this token once per page load,
  so a tab opened before a rotation checks out with a token from the old
  key. Set `SECRET_KEY_BASE_PREVIOUS` to the old value for one `@max_age`
  (30 days) after the rotation; `verify/1` tries the current key, then the
  previous one, with the same max age. Unset, only the current key verifies.
  """

  require Logger

  alias Engram.Logger.Metadata

  @salt "paddle_checkout"
  # A token is minted when the billing page loads config and is used at
  # checkout. The first webhook arrives within Paddle's retry window (about
  # two days); 30 days leaves room for a dashboard replay.
  @max_age 30 * 24 * 60 * 60

  @doc "The `custom_data` map the checkout overlay sends for `user_id`."
  @spec custom_data(Ecto.UUID.t()) :: %{user_id: Ecto.UUID.t(), sig: String.t()}
  def custom_data(user_id) do
    %{user_id: user_id, sig: Phoenix.Token.sign(current_key(), @salt, user_id)}
  end

  @doc """
  The verified user id from a webhook's `custom_data`. `:missing` when no
  `user_id` is present, `:unverified` when the signature is absent, invalid,
  expired, or minted for a different user.
  """
  @spec verify(term()) :: {:ok, Ecto.UUID.t()} | :missing | :unverified
  def verify(%{"user_id" => id} = custom_data) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         sig when is_binary(sig) <- custom_data["sig"],
         {:ok, ^uuid, key} <- verify_sig(sig) do
      Logger.info(
        "checkout_binding_verified key=#{key}",
        Metadata.with_category(:info, :billing, checkout_binding_key: key)
      )

      {:ok, uuid}
    else
      :error -> :missing
      _ -> :unverified
    end
  end

  def verify(_), do: :missing

  # `:unverified`, not KeyRing's `:error`: `verify/1` reads `:error` as an
  # uncastable `user_id` (`:missing`).
  defp verify_sig(sig) do
    keys = [
      current: current_key(),
      previous: Application.get_env(:engram, :secret_key_base_previous)
    ]

    case Engram.KeyRing.verify(keys, &Phoenix.Token.verify(&1, @salt, sig, max_age: @max_age)) do
      {:ok, _, _} = ok -> ok
      :error -> :unverified
    end
  end

  defp current_key, do: Application.fetch_env!(:engram, EngramWeb.Endpoint)[:secret_key_base]
end
