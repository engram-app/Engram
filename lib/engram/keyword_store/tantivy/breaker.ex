defmodule Engram.KeywordStore.Tantivy.Breaker do
  @moduledoc """
  Circuit breaker in front of every kwsearch search request: the live
  keyword leg (`Engram.KeywordStore.Tantivy`) and the shadow compare
  (`Engram.KeywordStore.Shadow`).

  Without it a hung kwsearch costs each search its full leg timeout (about
  1.1 s) before the fallback runs. With it, after `breaker_failures`
  unhealthy legs in a row the breaker opens for `breaker_open_ms`: legs are
  refused at once and the caller goes straight to its fallback (sparse
  store, dense-only, or `keyword_search_unavailable`), and shadow compares
  are skipped. After the window ONE leg runs as a probe (half-open): a
  healthy answer closes the breaker, a failure opens it for another full
  window. A probe whose caller died frees after the leg timeout plus 1 s.

  Unhealthy means kwsearch itself is down or overloaded: a timeout, a
  transport error, a crashed leg task, a 5xx or a 429. A 4xx or a bad body
  is an answer, so it counts as healthy and never trips the breaker.

  State is per node (BEAM-native, no Redis) and per kwsearch URL, in one
  `:atomics` array (`Engram.PersistentAtomics`): lock-free on the search
  path, no process to call. Config lives with the rest of kwsearch's, in
  `ServiceConfig.get(:kwsearch)` (`KWSEARCH_BREAKER_FAILURES`,
  `KWSEARCH_BREAKER_OPEN_MS`); the defaults are below.

  Emits `[:engram, :search, :keyword_breaker]` on every state change:
  measurement `state` (0 closed, 1 half-open, 2 open, the
  `engram_prom_ex_search_keyword_breaker_state` gauge), metadata `state`
  and a bounded `reason` (the failure that opened it, `probe_failed`, or
  `probe` / `healthy`).
  """

  alias Engram.KeywordStore.Tantivy.Client
  alias Engram.Logger.Metadata
  alias Engram.PersistentAtomics
  alias Engram.ServiceConfig

  require Logger

  @default_failures 5
  @default_open_ms 30_000
  @default_timeout_ms 1_000
  # A probe whose caller never reported back (killed mid-leg) frees after
  # the leg's own timeout plus this, so the breaker cannot stick half-open.
  @probe_grace_ms 1_000

  # Slots: failures in a row; open until (ms since VM start, 0 = closed);
  # probe held until (0 = none).
  @fails 1
  @open_until 2
  @probe_until 3

  @type ticket :: :closed | :probe

  @doc "Failures in a row that open the breaker, and how long it stays open."
  @spec config() :: %{failures: pos_integer(), open_ms: pos_integer(), probe_ms: pos_integer()}
  def config do
    cfg = ServiceConfig.get(:kwsearch, [])

    %{
      failures: Keyword.get(cfg, :breaker_failures, @default_failures),
      open_ms: Keyword.get(cfg, :breaker_open_ms, @default_open_ms),
      probe_ms: Keyword.get(cfg, :timeout_ms, @default_timeout_ms) + @probe_grace_ms
    }
  end

  @doc """
  May a kwsearch leg run now? `{:ok, ticket}` (hand the ticket and the leg's
  result to `release/3`), or `:open`: run the fallback, no request.
  """
  @spec acquire(integer()) :: {:ok, ticket()} | :open
  def acquire(now \\ now_ms()) do
    ref = ref()

    case :atomics.get(ref, @open_until) do
      0 -> {:ok, :closed}
      until when now < until -> :open
      _window_over -> take_probe(ref, now)
    end
  end

  defp take_probe(ref, now) do
    held = :atomics.get(ref, @probe_until)

    if held <= now and
         :atomics.compare_exchange(ref, @probe_until, held, now + config().probe_ms) == :ok do
      emit(:half_open, "probe")
      {:ok, :probe}
    else
      :open
    end
  end

  @doc """
  Records the leg run under `ticket`: healthy closes, unhealthy counts.
  `:no_request` (the leg had nothing to ask, e.g. a user with no vault)
  says nothing about kwsearch: no state change, and a probe frees its slot
  so the next leg probes.
  """
  @spec release(ticket(), {:ok, term()} | {:error, term()} | :no_request, integer()) :: :ok
  def release(ticket, result, now \\ now_ms())

  def release(:closed, :no_request, _now), do: :ok

  def release(:probe, :no_request, _now) do
    :atomics.put(ref(), @probe_until, 0)
    :ok
  end

  def release(ticket, result, now) do
    ref = ref()

    case {ticket, unhealthy(result)} do
      {_ticket, nil} -> close(ref)
      {:probe, reason} -> reopen(ref, reason, now)
      {:closed, reason} -> count_failure(ref, reason, now)
    end
  end

  @doc false
  # Tests only: Bypass ports are reused across tests, so each test that
  # points kwsearch at one starts from a closed breaker.
  @spec reset() :: :ok
  def reset do
    ref = ref()
    for slot <- [@fails, @open_until, @probe_until], do: :atomics.put(ref, slot, 0)
    :ok
  end

  @doc "True while legs are refused (open and no probe due)."
  @spec open?(integer()) :: boolean()
  def open?(now \\ now_ms()) do
    ref = ref()

    case :atomics.get(ref, @open_until) do
      0 -> false
      until -> now < until or :atomics.get(ref, @probe_until) > now
    end
  end

  # The success path stays read-only unless there is state to clear.
  defp close(ref) do
    if :atomics.get(ref, @fails) != 0, do: :atomics.put(ref, @fails, 0)

    if :atomics.get(ref, @open_until) != 0 and :atomics.exchange(ref, @open_until, 0) != 0 do
      :atomics.put(ref, @probe_until, 0)
      emit(:closed, "healthy")
    end

    :ok
  end

  # A probe outliving its hold (`probe_ms`) can fail after a newer probe
  # already closed the breaker: then it is one more failure in the run, not
  # a full open window against a kwsearch that is answering again.
  defp reopen(ref, reason, now) do
    if :atomics.get(ref, @open_until) == 0 do
      count_failure(ref, reason, now)
    else
      :atomics.put(ref, @open_until, now + config().open_ms)
      :atomics.put(ref, @probe_until, 0)
      emit(:open, "probe_failed")
    end
  end

  defp count_failure(ref, reason, now) do
    %{failures: failures, open_ms: open_ms} = config()

    if :atomics.add_get(ref, @fails, 1) >= failures and
         :atomics.compare_exchange(ref, @open_until, 0, now + open_ms) == :ok do
      :atomics.put(ref, @probe_until, 0)
      emit(:open, reason)
    end

    :ok
  end

  # nil when kwsearch answered (any 2xx-4xx, a bad body, a refused config);
  # else the bounded label of the outage.
  defp unhealthy({:error, {:kwsearch_status, s} = r}) when s >= 500 or s == 429,
    do: Client.reason_label(r)

  defp unhealthy({:error, {:kwsearch_transport, _mod} = r}), do: Client.reason_label(r)

  defp unhealthy({:error, r}) when r in [:timeout, :kwsearch_crashed],
    do: Client.reason_label(r)

  defp unhealthy(_answered), do: nil

  defp emit(state, reason) do
    level = if state == :open, do: :warning, else: :info

    Logger.log(
      level,
      "kwsearch breaker #{state}",
      Metadata.with_category(level, :search, reason: reason)
    )

    :telemetry.execute([:engram, :search, :keyword_breaker], %{state: gauge(state)}, %{
      state: state,
      reason: reason
    })

    :ok
  end

  defp gauge(:closed), do: 0
  defp gauge(:half_open), do: 1
  defp gauge(:open), do: 2

  # One breaker per kwsearch URL on this node (in tests, per Bypass port).
  defp ref do
    url = Keyword.get(ServiceConfig.get(:kwsearch, []), :url)
    PersistentAtomics.get({__MODULE__, url}, 3)
  end

  # Milliseconds since VM start: never negative, so 0 can mean "unset".
  defp now_ms do
    System.monotonic_time(:millisecond) -
      System.convert_time_unit(:erlang.system_info(:start_time), :native, :millisecond)
  end
end
