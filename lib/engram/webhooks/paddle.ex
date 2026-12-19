defmodule Engram.Webhooks.Paddle do
  @moduledoc """
  Verification for Paddle-signed webhooks.

  Paddle signs `"\#{ts}:\#{body}"` with HMAC-SHA256 using the notification
  secret and sends `paddle-signature: ts=<unix>;h1=<hex>`. Stale timestamps
  are rejected to prevent replay (`Engram.Webhooks.Svix.check_age/2`).

  `PADDLE_NOTIFICATION_SECRET` may hold several comma-separated secrets so the
  live secret can be rotated with no window of rejected webhooks. Paddle has
  no in-place rotate: create a second notification destination (new secret),
  deploy `old,new`, delete the old destination, then drop `old` once the
  `paddle_secret_index` on `paddle_webhook_received` stops showing 0. While
  both destinations exist every event arrives twice with the same `event_id`;
  `Engram.Webhooks.Idempotency` drops the second. A header may also carry
  several `h1=` values; any of them may match.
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
         {:ok, signatures} <- signatures(sig_header),
         :ok <- Svix.check_age(timestamp, max_age) do
      signed_payload = "#{timestamp}:#{payload}"

      secrets
      |> Enum.find_index(fn secret ->
        computed =
          :crypto.mac(:hmac, :sha256, secret, signed_payload) |> Base.encode16(case: :lower)

        Enum.any?(signatures, &Plug.Crypto.secure_compare(computed, &1))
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

  # Every `h1=` field: Paddle sends one per live secret while it rotates a
  # destination's key, in no promised order. Anchored to a field start so a
  # value like `xh1=` is not read as a signature.
  defp signatures(header) do
    case Regex.scan(~r/(?:^|;)h1=([a-f0-9]+)/, header, capture: :all_but_first) do
      [] -> {:error, "invalid signature format"}
      found -> {:ok, List.flatten(found)}
    end
  end

  defp extract(header, regex) do
    case Regex.run(regex, header) do
      [_, value] -> {:ok, value}
      _ -> {:error, "invalid signature format"}
    end
  end
end
