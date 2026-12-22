defmodule Engram.Billing.LimitCopy do
  @moduledoc """
  What the plan-limit refusals share: when a daily counter resets, and the
  upgrade URL the REST 402 carries (never an MCP tool result). One owner, so
  the search cap and the interactions cap cannot drift (both budgets are
  fixed 24h windows aligned to 00:00 UTC).
  """

  @day_ms 86_400_000

  @doc "The daily window length in ms (the Hammer scale for every daily budget)."
  @spec day_ms() :: 86_400_000
  def day_ms, do: @day_ms

  @doc ~s|"00:00 UTC (in about Nh)", hours rounded up.|
  @spec reset_phrase() :: String.t()
  def reset_phrase do
    hours = ceil(EngramWeb.RateLimiter.window_reset_ms(@day_ms) / 3_600_000)
    "00:00 UTC (in about #{hours}h)"
  end

  @doc "The configured upgrade URL (the REST 402's `upgrade_url`), nil when unset (self-host)."
  @spec upgrade_url() :: String.t() | nil
  def upgrade_url do
    case Application.get_env(:engram, :upgrade_url) do
      url when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end
end
