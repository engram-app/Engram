defmodule EngramWeb.RateLimiter do
  @moduledoc """
  Runtime-pluggable rate limiter. Call sites use `hit/3` and (in tests)
  `reset_buckets!/0`; this module routes to the configured concrete backend:

    * `:ets`             — `EngramWeb.RateLimiter.ETS` (default; per-node, no deps)
    * `:distributed_ets` — `EngramWeb.RateLimiter.DistributedETS` (cluster-shared
                           via PubSub broadcast; SaaS clustered-prod opt-in)

  Select via `config :engram, EngramWeb.RateLimiter, backend: :ets | :distributed_ets`.
  Because `use Hammer, backend:` is a compile-time choice, the two backends are
  separate modules and this façade dispatches at runtime — one release artifact
  serves both self-host (ETS) and SaaS (DistributedETS).

  ETS and DistributedETS are both in-memory and never fail in ways that require a
  fail-open guard; the prior Redis try/rescue path has been removed.
  """

  @type hit_result :: {:allow, non_neg_integer()} | {:deny, non_neg_integer()}

  @typedoc """
  Bounded limiter-purpose label for telemetry. A closed enum so the
  `engram_prom_ex_rate_limiter_hit_total` series can never carry the
  user_id / ip / request_path embedded in a bucket key.
  """
  @type purpose ::
          :preauth
          | :http
          | :oauth
          | :api_rps
          | :voyage_embed
          | :cimd_fetch
          | :ai_search
          | :mcp_complete
          | :mcp_tool_call
          | :interaction
          | :analytics_activity
          | :feedback
          | :client_logs
          | :folder_create
          | :folder_create_gate
          | :vault_tree_walk_gate
          | :vault_tree_children_gate
          | :rest_write
          | :vault_create
          | :checkout_status
          | :payment_link
          | :device_user_code
          | :email
          | :plugin_refusal
          | :blob_owner
          | :other

  @doc """
  Count a hit against `key` and emit `[:engram, :rate_limiter, :hit]` with the
  bounded `purpose` label and the allow/deny `result` (covers both backends).

  `increment` weights the hit (e.g. one hit per log line in a batch). Hammer
  counts a denied increment too, so a denied batch keeps the bucket over its
  limit until the window rolls.
  """
  @spec hit(String.t(), pos_integer(), non_neg_integer(), purpose(), pos_integer()) ::
          hit_result()
  def hit(key, scale_ms, limit, purpose \\ :other, increment \\ 1) do
    result =
      case backend() do
        :distributed_ets ->
          EngramWeb.RateLimiter.DistributedETS.hit(key, scale_ms, limit, increment)

        _ets ->
          EngramWeb.RateLimiter.ETS.hit(key, scale_ms, limit, increment)
      end

    count(purpose, elem(result, 0))
    result
  end

  @doc """
  Emit `[:engram, :rate_limiter, :hit]` for one decision. Public for a refusal
  made without a bucket (`Engram.ConcurrencyGate.run_or_refuse/4`).
  """
  @spec count(purpose(), :allow | :deny) :: :ok
  def count(purpose, result) do
    :telemetry.execute(
      [:engram, :rate_limiter, :hit],
      %{count: 1},
      %{purpose: purpose, result: result}
    )
  end

  @doc """
  How many hits `key` has left in its current `scale_ms` window under
  `limit`, WITHOUT counting one (Hammer's `get/2`): a gate that must not
  spend budget before it knows it will use it. On `:distributed_ets` it reads
  this node's counter, which peers' hits reach by broadcast (eventually
  consistent, as `hit/5`).
  """
  # `is_integer/1` keeps the arithmetic integer: an unguarded `limit` made
  # `limit - count` a number() to dialyzer (callers pass validated integers).
  @spec peek(String.t(), pos_integer(), non_neg_integer()) :: non_neg_integer()
  def peek(key, scale_ms, limit) when is_integer(limit) do
    count =
      case backend() do
        :distributed_ets -> EngramWeb.RateLimiter.DistributedETS.get(key, scale_ms)
        _ets -> EngramWeb.RateLimiter.ETS.get(key, scale_ms)
      end

    max(limit - count, 0)
  end

  @doc """
  Milliseconds until the current `scale_ms` window ends, when every bucket
  of that scale starts afresh. Both backends are Hammer's `:fix_window`,
  whose windows are epoch-aligned (`div(now, scale)`) on the same clock, so
  this is the wait a `{:deny, ms}` reports, without spending a hit to get it.
  """
  @spec window_reset_ms(pos_integer()) :: pos_integer()
  def window_reset_ms(scale_ms), do: scale_ms - rem(System.system_time(:millisecond), scale_ms)

  @doc """
  When the current `scale_ms` window ends, as Unix ms, from ONE read of the
  limiter's clock. Adding `window_reset_ms/1` to another clock's "now"
  (`DateTime.utc_now/0` is OS time) lands a millisecond or more off the
  boundary whenever the reads straddle a tick or the clocks drift.
  """
  @spec window_end_ms(pos_integer()) :: pos_integer()
  def window_end_ms(scale_ms) do
    now = System.system_time(:millisecond)
    now - rem(now, scale_ms) + scale_ms
  end

  @spec backend() :: :ets | :distributed_ets
  def backend do
    :engram |> Application.get_env(__MODULE__, []) |> Keyword.get(:backend, :ets)
  end

  if Mix.env() == :test do
    # Every scale a burst-then-deny test runs against is a multiple of 10s
    # (crdt edit/handshake budget 10s; HTTP, pre-auth, CIMD, telemetry 60s; AI
    # search 24h), so every window edge of every one of them is a 10s edge.
    @window_edge_ms 10_000
    # Longer than any burst takes, even under full-suite load (measured bursts
    # are 10-20ms), and short enough that the wait is rare: ~10% of calls, and
    # at most this long.
    @window_margin_ms 1_000

    @doc """
    Wipe every bucket and return at the start of a fresh window (test setup
    only). ETS-backed backends only.

    Wiping alone was half the promise. Hammer's `:fix_window` keys a count to
    `div(now, scale)`, so windows are epoch-aligned, and a burst that starts a
    few ms before an edge splits across two windows: the N+1th request lands
    in a new window as count 1 and is allowed. Every caller is a test about to
    burst and assert the last request is denied, so "fresh buckets" has to
    mean "with a window ahead to burst into". Measured: a 17ms CRDT burst
    across `07:22:10.000` (10s window) and an 11ms device-flow burst across
    `07:24:00.000` (60s window) both went red in one CI run.

    `burst_ms`: how long the caller's burst may take (default: the margin,
    for a burst of plain requests). A burst through a slow route passes its
    own: 11 logins hash 11 passwords, ~290 ms each on CI, and one such burst
    ran across `06:40:00.000` (2026-11-13). It must fit inside one 10s
    window.
    """
    def reset_buckets!(burst_ms \\ @window_margin_ms) when burst_ms < @window_edge_ms do
      clear_buckets!()
      await_fresh_window!(burst_ms)
    end

    @doc """
    `reset_buckets!/1`'s wait alone, wiping nothing: for an ASYNC test, whose
    buckets are its own (keyed by its fresh user) and which must not wipe the
    buckets of tests running beside it (`test/lint/async_bucket_reset_lint_test.exs`).
    """
    def await_fresh_window!(burst_ms \\ @window_margin_ms) when burst_ms < @window_edge_ms do
      case fresh_window_wait_ms(System.system_time(:millisecond), burst_ms) do
        0 -> :ok
        wait -> Process.sleep(wait)
      end

      :ok
    end

    @doc """
    Wipe every bucket without waiting for a fresh window (test setup only).

    For a reset that runs before every test (`Engram.DataCase`): the wait in
    `reset_buckets!/0` costs ~50 ms a call on average (10% of calls, up to
    1 s), and thousands of sync tests run one at a time. A test that bursts
    to a deny calls `reset_buckets!/0` itself.
    """
    def clear_buckets! do
      try do
        case backend() do
          :distributed_ets ->
            :ets.delete_all_objects(EngramWeb.RateLimiter.DistributedETS.Local)

          _ets ->
            :ets.delete_all_objects(EngramWeb.RateLimiter.ETS)
        end
      rescue
        # Safe no-op when the backend's ETS table isn't started (e.g. the
        # :distributed_ets supervisor isn't running under the current test config).
        ArgumentError -> :ok
      end

      :ok
    end

    @doc false
    # Pure, so the edge arithmetic is testable without a clock. Same clock and
    # same `div/rem` shape Hammer's fix_window uses.
    def fresh_window_wait_ms(now_ms, burst_ms \\ @window_margin_ms) do
      left = @window_edge_ms - rem(now_ms, @window_edge_ms)
      if left < burst_ms, do: left + 1, else: 0
    end
  end
end
