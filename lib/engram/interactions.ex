defmodule Engram.Interactions do
  @moduledoc """
  The `interactions_per_day` meter: every MCP `tools/call` a user makes
  (reads, lists, writes, search) spends one unit, on every credential.

  Why it exists: only embed searches were metered, so a Free user could run
  the whole app through MCP by never searching. This is the Free-tier wall for
  that path. `ai_searches_per_day` stays as the cost meter; a search spends
  from both.

  Same machinery as the search budget (`EngramWeb.RateLimiter`, a fixed 24h
  window aligned to 00:00 UTC, no database). A refused call still counts in the
  bucket, which only matters past the cap. Unlimited tiers and self-host
  (`Billing.cap/2` is nil) never touch the limiter.
  """

  alias Engram.Billing
  alias Engram.Billing.LimitCopy

  @doc """
  Spend one interaction. `:ok`, or `{:error, :interactions_exceeded, cap}`.
  `surface` is only the analytics label (`"mcp"`).
  """
  @spec charge(map(), String.t()) :: :ok | {:error, :interactions_exceeded, non_neg_integer()}
  def charge(user, surface) do
    case Billing.cap(user, :interactions_per_day) do
      limit when is_integer(limit) and limit > 0 ->
        case EngramWeb.RateLimiter.hit(
               "interactions:#{user.id}",
               LimitCopy.day_ms(),
               limit,
               :interaction
             ) do
          {:allow, _count} -> :ok
          {:deny, _retry_ms} -> refuse(user, limit, surface)
        end

      limit when is_integer(limit) ->
        refuse(user, limit, surface)

      _no_cap ->
        :ok
    end
  end

  defp refuse(user, limit, surface) do
    Engram.Analytics.track_limit_hit(user, :interactions_per_day, %{surface: surface})
    {:error, :interactions_exceeded, limit}
  end

  @doc "The refusal text a model relays to the user."
  @spec message(non_neg_integer()) :: String.t()
  def message(cap) do
    "interactions_per_day: the Free plan allows #{cap} Engram tool calls a day " <>
      "(every read, list, write and search counts) and you have used them all. " <>
      "Do not retry until the counter resets at #{LimitCopy.reset_phrase()}. " <>
      "Tell the user their notes are safe and unchanged, and that upgrading removes the " <>
      "daily limit" <> LimitCopy.upgrade_tail()
  end
end
