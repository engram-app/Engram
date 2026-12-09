defmodule Engram.Cluster.CacheSyncTest do
  use ExUnit.Case, async: false
  alias Engram.Cluster.CacheSync

  test "broadcast reaches a subscriber on the documented topic with the documented shape" do
    :ok = CacheSync.subscribe()
    :ok = CacheSync.broadcast({:dek_evict, 42})
    assert_receive {:cache_sync, {:dek_evict, 42}}
  end

  # A release eval loads the app without starting it: no `Engram.PubSub`.
  # Its boot steps close their ledgers there (`DataMigrations.mark_done/2`),
  # which evicts the readers' cached ledger answer cluster-wide. A raise
  # deferred the step, and the deferral reopened the ledger it had just
  # closed, on every boot (Engram#2865 review).
  test "in a loaded but unstarted app (a release eval) an eviction is a no-op, not a raise" do
    peer = Engram.ClusterCase.start_loaded!(&on_exit/1)

    assert :ok = :peer.call(peer, Engram.Notes.Location, :done_everywhere, ["note_name"])
    assert :ok = :peer.call(peer, CacheSync, :broadcast, [{:dek_evict, 1}])
  end

  test "topic/0 is stable" do
    assert is_binary(CacheSync.topic())
  end
end
