defmodule Engram.LastUsed do
  @moduledoc """
  The debounce behind a credential's "last used" stamp on the connections
  page (`api_keys.last_used`, `oauth_refresh_tokens.last_used_at`): at most
  one write per credential per hour per node.

  The node cache (`cache`, ttl :infinity) holds the last stamp this node
  wrote or saw. A node that has none trusts `stored`, the stamp the caller
  already read with the credential, so a freshly booted node does not write
  once for every active credential. The caller's `write` repeats the hour
  test in its UPDATE (it receives `now` and the `cutoff`), so nodes racing on
  one credential write once.
  """

  @debounce_seconds 3600

  @spec touch(
          atom(),
          term(),
          DateTime.t() | nil,
          (DateTime.t(), DateTime.t() -> term()),
          :second | :microsecond
        ) :: :ok
  def touch(cache, id, stored, write, precision \\ :microsecond) do
    last =
      case Engram.Cache.get(cache, id) do
        {:ok, ts} -> ts
        :miss -> stored
      end

    if stale?(last) do
      now = DateTime.utc_now(precision)
      write.(now, DateTime.add(now, -@debounce_seconds, :second))
      Engram.Cache.put(cache, id, now)
    else
      Engram.Cache.put(cache, id, last)
    end

    :ok
  end

  defp stale?(nil), do: true

  defp stale?(%DateTime{} = ts),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) >= @debounce_seconds
end
