defmodule Engram.Cluster.CacheSync do
  @moduledoc """
  Thin wrapper over `Engram.PubSub` for cross-node cache invalidation. Owns the
  single topic + message shape shared by the node-local caches that must evict
  cluster-wide when one node mutates shared state:

    * `Engram.Crypto.DekCache`     — after a DEK rotation / AAD rebind
    * `Engram.Cache`               — every registry cache, via `Engram.Cache.evict/2`
    * `Engram.DataMigrations`      — the cached `done?`, on `reopen/2`

  Pattern: the mutating node clears its OWN cache synchronously, then calls
  `broadcast/1` so peers evict. Each cache subscribes via `subscribe/0` from a
  process it owns and clears local state on its matching message. Receiving your
  own broadcast is harmless — eviction is idempotent and never re-broadcasts, so
  there is no loop.

  Message shape: `{:cache_sync, payload}` where payload is one of
  `{:dek_evict, user_id}`, `:dek_evict_all`, `{:engram_cache_evict, cache, key}`,
  `{:engram_cache_evict_many, cache, keys}`, `{:engram_cache_evict_all, cache}`, `{:data_migration_reopen, name, version}`. Each
  subscriber pattern-matches only its own payloads and ignores the rest.
  """

  @topic "cluster:cache_sync"

  # Spec matches Phoenix.PubSub.subscribe/2's success typing exactly — a wider
  # `{:error, term()}` trips Dialyzer's contract_supertype in CI.
  @spec subscribe() :: :ok | {:error, {:already_registered, pid()}}
  def subscribe, do: Phoenix.PubSub.subscribe(Engram.PubSub, @topic)

  # A release eval (`Engram.Release.migrate/0`, the notes repack) loads the
  # app without starting it: no PubSub, no cluster, no cache to tell. There a
  # broadcast raised `unknown registry`, so a boot step that had just closed
  # its ledger (`DataMigrations.mark_done/2` evicts cluster-wide) deferred
  # and reopened it, every boot.
  @spec broadcast(term()) :: :ok
  def broadcast(payload) do
    _ =
      if running?(),
        do: Phoenix.PubSub.broadcast(Engram.PubSub, @topic, {:cache_sync, payload})

    :ok
  end

  @doc """
  `broadcast/1` that skips `from` (a local subscriber that has already
  applied the payload synchronously). Remote subscribers still receive it.
  """
  @spec broadcast_from(pid() | nil, term()) :: :ok
  def broadcast_from(nil, payload), do: broadcast(payload)

  def broadcast_from(from, payload) do
    _ =
      if running?(),
        do: Phoenix.PubSub.broadcast_from(Engram.PubSub, from, @topic, {:cache_sync, payload})

    :ok
  end

  defp running?, do: Process.whereis(Engram.PubSub) != nil

  @spec topic() :: String.t()
  def topic, do: @topic
end
