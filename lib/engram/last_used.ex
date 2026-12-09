defmodule Engram.LastUsed do
  @moduledoc """
  The debounce behind every "last used" / "last active" stamp
  (`api_keys.last_used`, `oauth_refresh_tokens.last_used_at`,
  `usage_meters.last_active_at`): at most one write per id per hour per node.

  The node cache (`cache`) holds the last stamp this node wrote or saw. A
  node that has none trusts `stored`, the stamp already on the row (a value
  the caller read with the credential, or a 0-arity function that loads it),
  so a freshly booted node does not write once for every active id. A
  caller's `write` may repeat the hour test in its UPDATE (it receives `now`
  and the `cutoff`), so nodes racing on one id write once.

  A warm hit inside the window touches neither the DB nor the cache. The
  caches expire after `cache_ttl_ms/0` (twice the window), so an active id
  never misses (it is restamped before its entry expires) and an idle one is
  swept instead of holding a row for the life of the node.
  """

  @debounce_seconds 3600

  @doc "The debounce window, in seconds."
  @spec debounce_seconds() :: pos_integer()
  def debounce_seconds, do: @debounce_seconds

  @doc "TTL for a debounce cache (`Engram.Cache.Registry`): twice the window."
  @spec cache_ttl_ms() :: pos_integer()
  def cache_ttl_ms, do: 2 * @debounce_seconds * 1000

  @spec touch(
          atom(),
          term(),
          DateTime.t() | nil | (-> DateTime.t() | nil),
          (DateTime.t(), DateTime.t() -> term()),
          :second | :microsecond
        ) :: :ok
  def touch(cache, id, stored, write, precision \\ :microsecond) do
    case Engram.Cache.get(cache, id) do
      {:ok, last} ->
        if stale?(last), do: stamp(cache, id, write, precision)

      :miss ->
        last = if is_function(stored, 0), do: stored.(), else: stored

        if stale?(last),
          do: stamp(cache, id, write, precision),
          else: Engram.Cache.put(cache, id, last)
    end

    :ok
  end

  defp stamp(cache, id, write, precision) do
    now = DateTime.utc_now(precision)
    write.(now, DateTime.add(now, -@debounce_seconds, :second))
    Engram.Cache.put(cache, id, now)
  end

  defp stale?(nil), do: true

  defp stale?(%DateTime{} = ts),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) >= @debounce_seconds
end
