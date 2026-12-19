defmodule Engram.Webhooks.Paddle do
  @moduledoc """
  Verification for Paddle-signed webhooks.

  Paddle signs `"\#{ts}:\#{body}"` with HMAC-SHA256 using the notification
  secret and sends `paddle-signature: ts=<unix>;h1=<hex>`. Stale timestamps
  are rejected to prevent replay (`Engram.Webhooks.Svix.check_age/2`).

  `PADDLE_NOTIFICATION_SECRET` may hold several comma-separated secrets so the
  live secret can be rotated with no window of rejected webhooks: deploy
  `old,new`, switch Paddle to `new`, then drop `old` once the matched index
  stops showing 0.
  """

  alias Engram.RuntimeConfig
  alias Engram.Webhooks.Svix

  @max_age_seconds 300

  @doc """
  Verify a Paddle webhook against every configured secret. `secrets` is the
  raw comma-separated config value. Returns
  `{:ok, index}` with the zero-based position of the secret that matched, or
  `{:error, reason}`. Every secret is compared in constant time.
  """
  @spec verify(binary(), String.t(), String.t() | nil, keyword()) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def verify(payload, sig_header, secrets, opts \\ []) do
    max_age = Keyword.get(opts, :max_age_seconds, @max_age_seconds)

    with {:ok, secrets} <- parse_secrets(secrets),
         {:ok, timestamp} <- extract(sig_header, ~r/(?:^|;)ts=([^;]*)/),
         {:ok, expected} <- extract(sig_header, ~r/h1=([a-f0-9]+)/),
         :ok <- Svix.check_age(timestamp, max_age) do
      signed_payload = "#{timestamp}:#{payload}"

      secrets
      |> Enum.find_index(fn secret ->
        :crypto.mac(:hmac, :sha256, secret, signed_payload)
        |> Base.encode16(case: :lower)
        |> Plug.Crypto.secure_compare(expected)
      end)
      |> case do
        nil -> {:error, "invalid signature"}
        index -> {:ok, index}
      end
    end
  end

  # Fail clearly when no secret is set rather than letting :crypto.mac/4
  # crash on a nil key, and never treat an empty entry as a usable key.
  defp parse_secrets(raw) do
    case RuntimeConfig.csv_list(raw) do
      [] -> {:error, "webhook secret not configured"}
      secrets -> {:ok, secrets}
    end
  end

  defp extract(header, regex) do
    case Regex.run(regex, header) do
      [_, value] -> {:ok, value}
      _ -> {:error, "invalid signature format"}
    end
  end
end
