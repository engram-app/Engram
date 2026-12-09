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

  @typedoc """
  Where an upgrade link was shown, carried as `?src=` so the web app's
  `checkout_opened.source` names it (`frontend/src/billing/upgrade-source.ts`
  reads it; the values are in `UPGRADE_SOURCES`, `frontend/src/analytics/events.ts`).
  """
  @type source :: :mcp | :mcp_warn | :plugin | :email

  @doc """
  The upgrade sentence tail: `": <url>"` when a URL is set (SaaS), else `"."`.
  With a `source`, the URL carries `?src=<source>`.
  """
  @spec upgrade_tail(source() | nil) :: String.t()
  def upgrade_tail(source \\ nil) do
    case upgrade_url(source) do
      nil -> "."
      url -> ": #{url}"
    end
  end

  @doc """
  The configured upgrade URL, nil when unset (self-host). With a `source`,
  `src=<source>` joins the query, BEFORE the `#settings/billing` fragment: the
  web app is a browser router, so only a real query string reaches
  `location.search` (a `?` inside the fragment would be part of the hash).
  """
  @spec upgrade_url(source() | nil) :: String.t() | nil
  def upgrade_url(source \\ nil) do
    case Application.get_env(:engram, :upgrade_url) do
      url when is_binary(url) and url != "" -> with_source(url, source)
      _ -> nil
    end
  end

  defp with_source(url, nil), do: url

  defp with_source(url, source) when source in [:mcp, :mcp_warn, :plugin, :email] do
    uri = URI.parse(url)
    query = URI.decode_query(uri.query || "") |> Map.put("src", Atom.to_string(source))
    URI.to_string(%{uri | query: URI.encode_query(query)})
  end
end
