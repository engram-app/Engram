defmodule Engram.Billing.LimitCopy do
  @moduledoc """
  The wording every daily-budget refusal shares: when the counter resets and
  where to upgrade. One owner, so the search cap and the interactions cap
  cannot drift (both budgets are fixed 24h windows aligned to 00:00 UTC).
  """

  @day_ms 86_400_000

  @doc "The daily window length in ms (the Hammer scale for every daily budget)."
  @spec day_ms() :: pos_integer()
  def day_ms, do: @day_ms

  @doc ~s|"00:00 UTC (in about Nh)", hours rounded up.|
  @spec reset_phrase() :: String.t()
  def reset_phrase do
    hours = ceil(EngramWeb.RateLimiter.window_reset_ms(@day_ms) / 3_600_000)
    "00:00 UTC (in about #{hours}h)"
  end

  @doc "The upgrade sentence tail: `\": <url>\"` when a URL is set (SaaS), else `\".\"`."
  @spec upgrade_tail() :: String.t()
  def upgrade_tail do
    case Application.get_env(:engram, :upgrade_url) do
      url when is_binary(url) and url != "" -> ": #{url}"
      _ -> "."
    end
  end
end
