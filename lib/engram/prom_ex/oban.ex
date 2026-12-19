defmodule Engram.PromEx.Oban do
  @moduledoc """
  `PromEx.Plugins.Oban` with a queue-depth poll that reads only pending rows.

  Event metrics (job duration, queue time, producer, circuit breaker) are
  delegated unchanged. The poll is replaced: the bundled one runs
  `SELECT queue, state, count(id) FROM oban_jobs GROUP BY queue, state` with no
  WHERE clause (prom_ex 1.12 `plugins/oban.ex:433`), a seq scan over every
  retained row. In prod it was the #1 app statement: 466k calls since
  2026-09-25, ~10.6 ms and ~1,590 shared blocks (12.4 MB) per call.

  This poll counts only the non-terminal states, as literals so the planner
  serves it from Oban's `(state, queue, ...)` index, and emits the same series:
  `engram_prom_ex_oban_queue_length_count{name, queue, state}`, read by the
  `oban-queue-stalled` / `oban-no-consumer` alerts (available, executing).
  Like the original it emits 0 for every configured queue x state with no rows,
  and still reports a queue that has rows but no config (an orphaned queue).

  `completed`, `discarded` and `cancelled` are no longer published: counting
  them is the full-table read this module exists to avoid.

  Queue-time histograms (`job.queue.time`, `job.exception.queue.time`) are
  widened to 300 s. PromEx hardcodes `[10 .. 20_000]` ms for every job
  histogram, and embed queue wait sat past that top bucket for over 5% of jobs,
  so the p95 read as "20 s or more". The old boundaries stay, so existing
  `le` series and alerts keep their values; the module also owns the compiled
  calculator (`Engram.PromEx.Buckets`). Job duration is left as shipped.

  The group keeps the name `:oban_queue_poll_metrics`, so the web-role drop in
  `Engram.PromEx.drop_metrics_groups/1` and config/runtime.exs still applies.
  The poll honours `:poll_rate` and `:metric_prefix`; it always polls the
  default `Oban` instance (`:oban_supervisors` applies to event metrics only).
  """
  use PromEx.Plugin

  import Ecto.Query, only: [from: 2]

  @event [:prom_ex, :plugin, :oban, :queue, :length, :count]

  # Same set as `Oban.Job.unique_states(:incomplete)`. Inlined as literals so
  # the statement text and plan stay fixed; a bound `ANY($1)` would also match
  # the state-leading index.
  @pending_states ~w(suspended scheduled available executing retryable)

  defmodule QueueTimeBuckets do
    @moduledoc false
    use Engram.PromEx.Buckets, [10, 100, 500, 1_000, 5_000, 20_000, 60_000, 120_000, 300_000]
  end

  # After the metric prefix, as PromEx.Plugins.Oban names them.
  @queue_time_suffixes [
    [:job, :queue, :time, :milliseconds],
    [:job, :exception, :queue, :time, :milliseconds]
  ]

  @impl true
  def event_metrics(opts) do
    names = for suffix <- @queue_time_suffixes, do: metric_prefix(opts) ++ suffix

    opts
    |> PromEx.Plugins.Oban.event_metrics()
    |> Enum.map(&widen_queue_time(&1, names))
  end

  # PromEx.Plugins.Oban takes no bucket option; rewrite the two queue-time
  # distributions it returns rather than fork it.
  defp widen_queue_time(%PromEx.MetricTypes.Event{} = group, names) do
    metrics =
      Enum.map(group.metrics, fn
        %Telemetry.Metrics.Distribution{name: name} = dist ->
          if name in names,
            do: %{dist | reporter_options: Engram.PromEx.Buckets.opts(QueueTimeBuckets)},
            else: dist

        other ->
          other
      end)

    %{group | metrics: metrics}
  end

  defp widen_queue_time(other, _names), do: other

  # The prefix PromEx.Plugins.Oban uses, so the poll and the bucket override
  # name the same series it does.
  defp metric_prefix(opts),
    do:
      Keyword.get_lazy(opts, :metric_prefix, fn ->
        PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :oban)
      end)

  @impl true
  def polling_metrics(opts) do
    Polling.build(
      :oban_queue_poll_metrics,
      Keyword.get(opts, :poll_rate, 5_000),
      {__MODULE__, :execute_queue_metrics, []},
      [
        last_value(
          metric_prefix(opts) ++ [:queue, :length, :count],
          event_name: @event,
          description: "Jobs in the queue in the designated (non-terminal) state",
          measurement: :count,
          tags: [:name, :queue, :state]
        )
      ]
    )
  end

  @doc false
  def execute_queue_metrics do
    if is_pid(Oban.Registry.whereis(Oban)), do: emit_queue_depth(Oban.config())
    :ok
  end

  @doc false
  def emit_queue_depth(%Oban.Config{} = conf) do
    counts = conf |> Oban.Repo.all(pending_query()) |> Map.new()
    name = PromEx.Utils.normalize_module_name(conf.name)

    zeros =
      for {queue, _} <- conf.queues,
          state <- @pending_states,
          into: %{},
          do: {{to_string(queue), state}, 0}

    zeros
    |> Map.merge(counts)
    |> Enum.each(fn {{queue, state}, count} ->
      :telemetry.execute(@event, %{count: count}, %{name: name, queue: queue, state: state})
    end)
  end

  @doc false
  def pending_query do
    from(j in Oban.Job,
      where: j.state in @pending_states,
      group_by: [j.queue, j.state],
      select: {{j.queue, j.state}, count(j.id)}
    )
  end
end
