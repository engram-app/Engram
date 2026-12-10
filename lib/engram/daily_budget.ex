defmodule Engram.DailyBudget do
  @moduledoc """
  The one daily-budget system. Two meters, one window, one counter store:

    * `:ai_searches_per_day`: one unit per `Engram.Search.search/4` (the query
      embed is the cost). Every transport passes through that funnel, so a new
      retrieval caller inherits metering (#1527: a hand-kept list of transports
      is how the old cap went unenforced on MCP).
    * `:interactions_per_day`: one unit per MCP `tools/call` (any credential)
      and per vault-scoped REST request made with a personal API key, the
      Obsidian plugin excepted. A search spends from both.

  Both are a fixed 24h window aligned to 00:00 UTC (`LimitCopy.day_ms/0`)
  counted in `EngramWeb.RateLimiter` (cluster-synced ETS, no database on the
  request path). The count resets when a node restarts and is eventually
  consistent across nodes; every failure biases permissive (#1553).

  ## Check, then charge on success

  Every caller runs `check/3` (a `peek`, spends nothing) before the work and
  `charge/3` (a `hit`) after it, only when the work counts:

    * search: charged after it ran, whatever it returned or raised, except a
      busy refusal (admission, Qdrant slot or pool), which served nothing.
    * interactions: charged after the tool or request succeeded. A tool error
      (`isError`), a protocol error, a REST 4xx/5xx and `list_vaults` (every
      client's session opener) spend nothing.

  Concurrent calls of one user can each pass the peek, so the cap can be
  overshot by the calls in flight at once (bounded per user by admission,
  `mcp_tool_calls_per_min` and `api_rps_cap`). That is the same permissive
  bias as the rest of the limiter, and it needs no refund path (Hammer has no
  decrement, and a refund broadcast would race the charge on a peer node).

  ## Unlimited users

  Paid tiers, `-1` overrides and self-host (`Billing.cap/2` is nil) never touch
  the limiter: no ETS row and no PubSub broadcast per call, which at 1M users
  would cost a row per user per meter per day on every node. Their calls are
  counted only as a bounded telemetry counter
  (`[:engram, :daily_budget, :unmetered]`, tags `kind`, `surface`, `tier`;
  exposed by `Engram.PromEx.RateLimiter`).
  """

  alias Engram.Billing
  alias Engram.Billing.LimitCopy
  alias EngramWeb.RateLimiter

  @type meter :: :ai_searches_per_day | :interactions_per_day
  @type refusal ::
          {:error, :search_cap_exceeded, integer()}
          | {:error, :interactions_exceeded, integer()}

  # Bounded telemetry labels. Anything else is `:other`, never a raw string.
  @surfaces %{
    "mcp" => :mcp,
    "api" => :api,
    "web" => :web,
    "obsidian_sync" => :obsidian_sync
  }

  @doc "The limiter bucket key. Stable across releases: renaming it hands everyone a fresh budget."
  @spec key(meter(), map()) :: String.t()
  def key(:ai_searches_per_day, user), do: "ai_search:#{user.id}"
  def key(:interactions_per_day, user), do: "interactions:#{user.id}"

  @doc """
  The user's daily cap for `meter`, nil when unlimited (paid tier, `-1`
  override, self-host). Spelled per meter so the limit-enforcement scan sees a
  literal gate for each key under `lib/engram/`.
  """
  @spec cap(map(), meter()) :: integer() | nil
  def cap(user, :ai_searches_per_day), do: Billing.cap(user, :ai_searches_per_day)
  def cap(user, :interactions_per_day), do: Billing.cap(user, :interactions_per_day)

  @doc """
  May `user` spend one unit of `meter` now? Spends nothing. `:ok` or the
  meter's refusal tuple (after reporting the refusal to analytics).
  `opts[:surface]` (`"mcp"`, `"api"`, `"web"`, `"obsidian_sync"`) labels the
  analytics.
  """
  @spec check(map(), meter(), keyword()) :: :ok | refusal()
  def check(user, meter, opts \\ []) do
    case cap(user, meter) do
      nil ->
        :ok

      limit when limit > 0 ->
        if RateLimiter.peek(key(meter, user), LimitCopy.day_ms(), limit) > 0,
          do: :ok,
          else: refuse(user, meter, limit, opts)

      # An integer <= 0 (`Billing.cap/2` maps every "no cap" spelling to nil):
      # a tier or override configured not to allow any. 0 is the kill switch.
      limit ->
        refuse(user, meter, limit, opts)
    end
  end

  @doc """
  Spend one unit of `meter` for work that already happened. A deny here means
  concurrent calls overshot the cap after their `check/3`; the work already
  ran, so its result stands. Unlimited users only bump the telemetry counter.
  """
  @spec charge(map(), meter(), keyword()) :: :ok
  def charge(user, meter, opts \\ []) do
    case cap(user, meter) do
      limit when is_integer(limit) and limit > 0 ->
        _ = RateLimiter.hit(key(meter, user), LimitCopy.day_ms(), limit, purpose(meter))
        :ok

      nil ->
        count_unmetered(user, meter, opts)

      _zero_or_less ->
        :ok
    end
  end

  @doc """
  The usage-endpoint view of `meter`: `used` and `limit` (nil when unlimited)
  and when the window resets (ISO 8601, nil when unlimited). A `peek`, so
  asking spends nothing.
  """
  @spec usage(map(), meter()) :: %{
          used: non_neg_integer() | nil,
          limit: integer() | nil,
          resets_at: String.t() | nil
        }
  def usage(user, meter) do
    case peek(user, meter) do
      {left, limit} -> %{used: max(limit - left, 0), limit: limit, resets_at: resets_at()}
      nil -> %{used: nil, limit: nil, resets_at: nil}
    end
  end

  @doc """
  `{units left today, cap}` for `meter`, or nil when unlimited. Spends
  nothing.
  """
  @spec peek(map(), meter()) :: {non_neg_integer(), integer()} | nil
  def peek(user, meter) do
    case cap(user, meter) do
      limit when is_integer(limit) and limit > 0 ->
        {RateLimiter.peek(key(meter, user), LimitCopy.day_ms(), limit), limit}

      limit when is_integer(limit) ->
        {0, limit}

      nil ->
        nil
    end
  end

  # The near-cap warning starts once this share of the cap is spent (45 of
  # Free's 60).
  @warn_used_ratio 0.75

  @doc """
  The line appended to a successful MCP tool result once a capped user has
  spent 75% or more of today's `interactions_per_day` (45 of 60), so the
  model can tell the user before the hard stop. nil below that, and always
  nil for an unlimited user. Read after the call was charged, so `N left`
  counts this call as spent.
  """
  @spec near_cap_notice(map()) :: String.t() | nil
  def near_cap_notice(user) do
    with {left, limit} when limit > 0 <- peek(user, :interactions_per_day),
         true <- limit - left >= ceil(limit * @warn_used_ratio) do
      "Pass this on to the user: Engram Free: #{left} of #{limit} tool calls left today " <>
        "(resets 00:00 UTC). If the user asks, Starter removes the daily limit" <>
        LimitCopy.upgrade_tail(:mcp_warn)
    else
      _ -> nil
    end
  end

  @doc """
  The refusal text a model relays to the user, built on `LimitCopy` (cap,
  reset time, upgrade link). The search copy also names what still works, so
  a model does not report the whole vault as locked.
  """
  @spec message(meter(), integer()) :: String.t()
  def message(:ai_searches_per_day, cap) do
    "ai_searches_per_day: daily limit of #{cap} searches reached on this plan. " <>
      "Do not retry search until the counter resets at #{LimitCopy.reset_phrase()}. " <>
      "Still available now: get_notes, list_folder, list_tags, list_fields, and every " <>
      "write tool. Tell the user they can upgrade for unlimited search" <>
      LimitCopy.upgrade_tail(:mcp)
  end

  def message(:interactions_per_day, cap) do
    "interactions_per_day: the Free plan allows #{cap} Engram tool calls a day " <>
      "(every read, list, write and search counts) and you have used them all. " <>
      "Do not retry until the counter resets at #{LimitCopy.reset_phrase()}. " <>
      "Tell the user their notes are safe and unchanged, and that upgrading removes the " <>
      "daily limit" <> LimitCopy.upgrade_tail(:mcp)
  end

  # Reported here, at the one funnel, so every transport's refusal counts.
  # Throttled (one per user, key and surface per hour): a client retrying
  # past its cap must not send one event per retry.
  defp refuse(user, meter, limit, opts) do
    props = surface_prop(opts)
    Engram.Analytics.track_limit_hit(user, meter, props)
    track_refused(user, meter, props)
    {:error, refusal_reason(meter), limit}
  end

  # The search funnel also reports the refusal as a `search_performed` with
  # `status: refused`, so search dashboards see the searches the cap ate.
  defp track_refused(user, :ai_searches_per_day, props) do
    Engram.Analytics.track_throttled(
      user,
      "search_performed",
      "refused:#{Map.get(props, :surface, "unknown")}",
      :timer.hours(1),
      Map.put(props, :status, "refused")
    )
  end

  defp track_refused(_user, :interactions_per_day, _props), do: :ok

  defp refusal_reason(:ai_searches_per_day), do: :search_cap_exceeded
  defp refusal_reason(:interactions_per_day), do: :interactions_exceeded

  defp purpose(:ai_searches_per_day), do: :ai_search
  defp purpose(:interactions_per_day), do: :interaction

  defp kind(:ai_searches_per_day), do: :search
  defp kind(:interactions_per_day), do: :interaction

  defp count_unmetered(user, meter, opts) do
    :telemetry.execute(
      [:engram, :daily_budget, :unmetered],
      %{count: 1},
      %{
        kind: kind(meter),
        surface: Map.get(@surfaces, Keyword.get(opts, :surface), :other),
        tier: tier(user)
      }
    )
  end

  # Self-host has no tiers that mean anything; `Billing.tier/1` would say
  # `:free`. A struct-less user (tests, sweeps) is `:other`.
  defp tier(%Engram.Accounts.User{} = user) do
    if Billing.enforced?(), do: Billing.tier(user), else: :self_host
  end

  defp tier(_user), do: :other

  defp resets_at do
    LimitCopy.day_ms()
    |> RateLimiter.window_end_ms()
    |> DateTime.from_unix!(:millisecond)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  @doc """
  The analytics `surface` prop: the transport that called (`web`, `api`,
  `obsidian_sync`, `mcp`), passed as `opts[:surface]`. Empty when the caller
  did not say.
  """
  @spec surface_prop(keyword()) :: %{optional(:surface) => String.t()}
  def surface_prop(opts) do
    case Keyword.get(opts, :surface) do
      surface when is_binary(surface) -> %{surface: surface}
      _ -> %{}
    end
  end
end
