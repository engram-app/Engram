defmodule Engram.KeywordStore.Tantivy.BreakerTest do
  @moduledoc """
  The kwsearch circuit breaker: closed until `breaker_failures` unhealthy
  legs in a row, then open for `breaker_open_ms` (no request at all), then
  one probe at a time (half-open) that closes it on a healthy answer or
  opens it again on a failure. State is per node and per kwsearch URL, so
  each test names its own URL.
  """
  use ExUnit.Case, async: true

  alias Engram.KeywordStore.Tantivy.Breaker
  alias Engram.ServiceConfig

  @event [:engram, :search, :keyword_breaker]

  setup do
    ServiceConfig.put_override(:kwsearch,
      url: "http://breaker-#{System.unique_integer([:positive])}.test",
      timeout_ms: 1_000,
      breaker_failures: 3,
      breaker_open_ms: 30_000
    )

    ref = :telemetry_test.attach_event_handlers(self(), [@event])
    %{ref: ref}
  end

  defp fail(now, reason \\ :timeout) do
    {:ok, ticket} = Breaker.acquire(now)
    :ok = Breaker.release(ticket, {:error, reason}, now)
  end

  test "closed: every leg runs until the failure threshold" do
    assert {:ok, :closed} = Breaker.acquire(0)
    fail(0)
    fail(1)
    assert {:ok, :closed} = Breaker.acquire(2)
  end

  test "opens on consecutive failures and refuses legs while open", %{ref: ref} do
    for t <- 0..2, do: fail(t)

    assert_received {@event, ^ref, %{state: 2}, %{state: :open, reason: ":timeout"}}
    assert Breaker.acquire(3) == :open
    assert Breaker.acquire(30_001) == :open
    assert Breaker.open?(3)
  end

  test "a healthy answer resets the failure run" do
    fail(0)
    fail(1)
    {:ok, ticket} = Breaker.acquire(2)
    :ok = Breaker.release(ticket, {:ok, []}, 2)
    fail(3)
    fail(4)
    assert {:ok, :closed} = Breaker.acquire(5)
  end

  test "a client-side error (4xx, bad body) is no kwsearch outage" do
    for {r, t} <- Enum.with_index([{:kwsearch_status, 400}, :kwsearch_bad_body, :no_url]) do
      fail(t, r)
    end

    fail(3, {:kwsearch_status, 404})
    assert {:ok, :closed} = Breaker.acquire(4)
  end

  test "5xx, 429, transport errors and crashes count as failures" do
    fail(0, {:kwsearch_status, 503})
    fail(1, {:kwsearch_transport, Req.TransportError})
    fail(2, :kwsearch_crashed)
    assert Breaker.acquire(3) == :open

    ServiceConfig.put_override(:kwsearch,
      url: "http://breaker-429-#{System.unique_integer([:positive])}.test",
      breaker_failures: 1
    )

    fail(0, {:kwsearch_status, 429})
    assert Breaker.acquire(1) == :open
  end

  test "half-open: after the open window one probe runs, the rest stay refused",
       %{ref: ref} do
    for t <- 0..2, do: fail(t)
    after_window = 2 + 30_000

    assert {:ok, :probe} = Breaker.acquire(after_window)
    assert_received {@event, ^ref, %{state: 1}, %{state: :half_open}}
    assert Breaker.acquire(after_window + 1) == :open
  end

  test "half-open: a healthy probe closes the breaker", %{ref: ref} do
    for t <- 0..2, do: fail(t)
    {:ok, :probe} = Breaker.acquire(30_002)

    :ok = Breaker.release(:probe, {:ok, []}, 30_010)

    assert_received {@event, ^ref, %{state: 0}, %{state: :closed}}
    assert {:ok, :closed} = Breaker.acquire(30_011)
    refute Breaker.open?(30_011)
  end

  test "half-open: a failed probe opens it for another full window", %{ref: ref} do
    for t <- 0..2, do: fail(t)
    {:ok, :probe} = Breaker.acquire(30_002)

    :ok = Breaker.release(:probe, {:error, :timeout}, 31_000)

    assert_received {@event, ^ref, %{state: 2}, %{state: :open, reason: "probe_failed"}}
    assert Breaker.acquire(31_001) == :open
    assert Breaker.acquire(60_999) == :open
    assert {:ok, :probe} = Breaker.acquire(61_000)
  end

  test "half-open: a probe that sent no request frees the slot, still open", %{ref: ref} do
    for t <- 0..2, do: fail(t)
    {:ok, :probe} = Breaker.acquire(30_002)

    :ok = Breaker.release(:probe, :no_request, 30_003)

    refute_received {@event, ^ref, _, %{state: :closed}}
    assert {:ok, :probe} = Breaker.acquire(30_004)
  end

  test "closed: a leg that sent no request neither resets nor adds to the run" do
    fail(0)
    fail(1)
    {:ok, :closed} = Breaker.acquire(2)
    :ok = Breaker.release(:closed, :no_request, 2)
    fail(3)
    assert Breaker.acquire(4) == :open
  end

  test "a probe never released (its caller died) frees after the leg timeout" do
    for t <- 0..2, do: fail(t)
    {:ok, :probe} = Breaker.acquire(30_002)

    assert Breaker.acquire(30_500) == :open
    assert {:ok, :probe} = Breaker.acquire(30_002 + 1_000 + 1_001)
  end

  test "a stale probe failing after a newer probe closed it does not reopen it" do
    for t <- 0..2, do: fail(t)
    {:ok, :probe} = Breaker.acquire(30_002)
    {:ok, :probe} = Breaker.acquire(32_003)
    :ok = Breaker.release(:probe, {:ok, []}, 32_010)

    :ok = Breaker.release(:probe, {:error, :timeout}, 32_100)

    assert {:ok, :closed} = Breaker.acquire(32_101)
  end

  test "reset/0 clears this URL's breaker (tests reuse Bypass ports)" do
    for t <- 0..2, do: fail(t)
    assert Breaker.acquire(3) == :open

    :ok = Breaker.reset()

    assert {:ok, :closed} = Breaker.acquire(4)
    fail(5)
    fail(6)
    assert {:ok, :closed} = Breaker.acquire(7)
  end

  test "breakers of two kwsearch URLs are independent" do
    for t <- 0..2, do: fail(t)
    assert Breaker.acquire(3) == :open

    ServiceConfig.put_override(:kwsearch, url: "http://other-#{System.unique_integer()}.test")
    assert {:ok, :closed} = Breaker.acquire(3)
  end
end
