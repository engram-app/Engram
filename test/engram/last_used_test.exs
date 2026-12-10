defmodule Engram.LastUsedTest do
  # The "last used" / "last active" debounce caches held one row per
  # credential or user for the life of the node (ttl :infinity), so a node's
  # memory grew with every grant, key and user it ever served (about 1M rows
  # at 1M users, revoked grants and deleted keys included). Their TTL now
  # outlives the debounce window, so an active entry never misses and an idle
  # one is swept.
  use Engram.DataCase, async: false

  alias Engram.Cache
  alias Engram.Cache.Registry
  alias Engram.LastUsed

  @caches [:api_key_used, :oauth_grant_used, :activity]

  setup do
    Enum.each(@caches, &Cache.clear_local/1)
    :ok
  end

  test "every debounce cache expires, after the debounce window" do
    for cache <- @caches do
      ttl = Registry.fetch!(cache).ttl
      assert is_integer(ttl), "#{cache} never expires"
      assert ttl > LastUsed.debounce_seconds() * 1000, "#{cache} expires inside the window"
    end
  end

  test "a stale stamp writes once, then a warm hit writes nothing" do
    id = Ecto.UUID.generate()
    me = self()
    write = fn now, cutoff -> send(me, {:write, now, cutoff}) end

    assert :ok = LastUsed.touch(:oauth_grant_used, id, nil, write)
    assert_received {:write, now, cutoff}
    assert DateTime.diff(now, cutoff, :second) == LastUsed.debounce_seconds()

    # Pin a sentinel expiry so a re-put is caught even inside the same
    # millisecond (a real expiry could be rewritten to the same value).
    table = Registry.table(:oauth_grant_used)
    [{^id, value, _}] = :ets.lookup(table, id)
    sentinel = System.monotonic_time(:millisecond) + 999_999_999
    true = :ets.insert(table, {id, value, sentinel})

    assert :ok = LastUsed.touch(:oauth_grant_used, id, nil, write)
    refute_received {:write, _, _}
    # A hit inside the window leaves the row alone (no ETS write per call).
    assert [{^id, _, ^sentinel}] = :ets.lookup(table, id)
  end

  test "a cold node trusts a fresh stored stamp, loaded lazily" do
    id = Ecto.UUID.generate()
    me = self()
    recent = DateTime.add(DateTime.utc_now(), -5, :minute)

    load = fn ->
      send(me, :loaded)
      recent
    end

    assert :ok = LastUsed.touch(:activity, id, load, fn _, _ -> send(me, :write) end)
    assert_received :loaded
    refute_received :write

    # Warm now: the stored stamp is not loaded again.
    assert :ok = LastUsed.touch(:activity, id, load, fn _, _ -> send(me, :write) end)
    refute_received :loaded
  end

  test "a cold node with a stale stored stamp writes" do
    id = Ecto.UUID.generate()
    me = self()
    old = DateTime.add(DateTime.utc_now(), -2, :hour)

    assert :ok = LastUsed.touch(:api_key_used, id, old, fn _, _ -> send(me, :write) end, :second)
    assert_received :write
  end
end
