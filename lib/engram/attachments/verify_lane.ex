defmodule Engram.Attachments.VerifyLane do
  @moduledoc """
  Backpressure for the v3 verify and seal lane (spec
  `docs/superpowers/specs/2026-12-16-attachments-v3-compression.md`
  section 6). Staged (MCP) upload seal jobs (`Engram.Workers.SealAttachment`,
  spec 2026-12-18 section 7) run on the same queue with the same
  `size_bytes` arg, so their backlog is summed here too, unweighted (a known
  launch limit: a seal costs about twice a verify per byte). The per-user hourly budget alone does not bound the lane's
  aggregate, so direct start also asks whether the lane is behind, measured
  on the lane itself: the `available` jobs in queue `attachment_verify_v3`,
  their oldest `scheduled_at` and their summed `size_bytes` (a job arg the
  worker's timeout already reads). Behind, a new v3 file answers
  `format_unsupported` and the client seals it v2; waiting jobs still drain.

  Not row age: a verify a deploy cut stays `executing` until Lifeline
  rescues it, and a job in retry backoff is `retryable`; neither is in the
  lane's wait, so neither counts here.

  Small staged files (`Uploads.small_staged?/1`) seal on their own queue,
  `attachment_seal_small`. Its wait is read in the same query and answers
  `small_behind?/0`: past `small_wait_limit_s/0` nothing is draining it (the
  worker is down, or far behind), so a new small staged start is told to
  retry (`:sealing_busy`) instead of being accepted into a wait with no end.

  `oban_jobs` has no RLS, so the read runs on the app pool: one query on
  Oban's `(state, queue, priority, scheduled_at, id)` index. Each node reads
  it at most every 30 s (`refresh/0`, polled by
  `Engram.PromEx.Reliability`, which also publishes the lane-wait gauge) and
  keeps it in its `Engram.Cache` (`:verify_lane`). The thresholds are
  `ServiceConfig` values read on every call, so lowering one takes effect at
  the next start, with no deploy:

    * `v3_backpressure_age`: seconds, default 600;
    * `v3_backpressure_bytes`: default 200 GiB.
  """

  import Ecto.Query

  alias Engram.Repo
  alias Engram.ServiceConfig

  @queue "attachment_verify_v3"
  @small_queue "attachment_seal_small"
  # A small seal takes about 2 s and one user may queue 50 of them, two at a
  # time, so a healthy worker stays well under this.
  @small_wait_s 120
  @default_age_s 600
  @default_bytes 200 * 1024 * 1024 * 1024
  @gauge_event [:engram, :attachments, :verify_v3_lane]

  @type stats :: %{
          oldest_wait_s: non_neg_integer() | nil,
          bytes: non_neg_integer(),
          small_wait_s: non_neg_integer() | nil
        }

  @doc "The verify queue this lane measures."
  def queue, do: @queue

  @doc "The queue small staged files are sealed on."
  def small_queue, do: @small_queue

  @doc "How long the oldest small seal may wait before `small_behind?/0`, seconds."
  def small_wait_limit_s, do: @small_wait_s

  @doc "Default `v3_backpressure_age`, seconds."
  def default_age_s, do: @default_age_s

  @doc "Default `v3_backpressure_bytes`."
  def default_bytes, do: @default_bytes

  @doc """
  Whether the lane is behind: its oldest available job has waited past
  `v3_backpressure_age`, or its available jobs hold more than
  `v3_backpressure_bytes` of plaintext.
  """
  @spec behind?() :: boolean()
  def behind? do
    %{oldest_wait_s: wait, bytes: bytes} = stats()

    (wait != nil and wait > ServiceConfig.get(:v3_backpressure_age, @default_age_s)) or
      bytes > ServiceConfig.get(:v3_backpressure_bytes, @default_bytes)
  end

  @doc """
  Whether small seals are not being drained: the oldest available one has
  waited past `small_wait_limit_s/0`.
  """
  @spec small_behind?() :: boolean()
  def small_behind? do
    wait = stats().small_wait_s
    wait != nil and wait > @small_wait_s
  end

  @doc "The lane as this node last read it (read now on a cache miss)."
  @spec stats() :: stats()
  def stats, do: Engram.Cache.fetch(:verify_lane, :stats, &read/0)

  @doc """
  Reads the lane, stores it in this node's cache and emits the lane-wait
  gauge event. The poller's entry point.
  """
  @spec refresh() :: stats()
  def refresh do
    stats = read()
    :ok = Engram.Cache.put(:verify_lane, :stats, stats)
    :telemetry.execute(@gauge_event, %{wait_s: stats.oldest_wait_s || 0}, %{})
    stats
  end

  @doc "The gauge event `refresh/0` emits (`%{wait_s: seconds}`)."
  def gauge_event, do: @gauge_event

  # Only `available`: an `executing`, `retryable` or `scheduled` job is not
  # waiting in the lane.
  defp read do
    lanes =
      Repo.all(
        from(j in Oban.Job,
          where: j.state == "available" and j.queue in [@queue, @small_queue],
          group_by: j.queue,
          select:
            {j.queue,
             {min(j.scheduled_at),
              type(
                coalesce(sum(fragment("(?->>'size_bytes')::bigint", j.args)), 0),
                :integer
              )}}
        )
      )
      |> Map.new()

    {oldest, bytes} = Map.get(lanes, @queue, {nil, 0})
    {small_oldest, _bytes} = Map.get(lanes, @small_queue, {nil, 0})

    %{oldest_wait_s: wait_s(oldest), bytes: bytes, small_wait_s: wait_s(small_oldest)}
  end

  defp wait_s(nil), do: nil
  defp wait_s(%DateTime{} = at), do: max(DateTime.diff(DateTime.utc_now(), at, :second), 0)
end
