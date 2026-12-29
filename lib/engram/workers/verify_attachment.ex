defmodule Engram.Workers.VerifyAttachment do
  @moduledoc """
  Reads back one client-sealed attachment write and records its verdict
  (`Engram.Attachments.Verify.run/1`; spec 2026-12-09 section 4, "Verify
  queue"). Inserted in the direct complete's own transaction, so a pending
  row always has a job.

  Also runs the recheck of a row whose object a restore replaced
  (`Engram.Attachments.Verify.queue_recheck/2`), under the same bounds.

  Bounded on purpose, so a persistent failure reaches the sweep's give-up
  instead of answering 503 for days (Oban's defaults would keep it
  `retryable` for about 12 days):

    * `max_attempts: 8`, backoff 30 s doubling to a 10-minute cap with up to
      10% jitter (the 7 waits sum to at most about 39 minutes);
    * `timeout/1` = 2 minutes + 15 s per started GB of `size_bytes`;
    * a snooze (a key that does not unwrap, a rotation holding the user)
      is 60 s and capped at #{10}: past it the job errors, spends attempts
      and is discarded, and the sweep takes it from there.

  Unique per row version (`Engram.Jobs`), including `executing`, with no
  time window: a verify that outlives a minute must not be duplicated and
  counted by the sweep.
  """
  use Oban.Worker,
    queue: :attachment_verify,
    max_attempts: 8,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Attachments.Verify

  @snooze_s 60
  @snooze_cap 10
  @gib 1_073_741_824

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: Engram.Jobs.capped_backoff(30, attempt - 1, 600, 0.1)

  @impl Oban.Worker
  def timeout(%Oban.Job{args: args}), do: timeout_ms(args["size_bytes"])

  @doc "2 minutes + 15 s per started GB of `size_bytes`."
  @spec timeout_ms(non_neg_integer() | nil) :: pos_integer()
  def timeout_ms(size) when is_integer(size) and size > 0,
    do: :timer.minutes(2) + :timer.seconds(15) * div(size + @gib - 1, @gib)

  def timeout_ms(_size), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    case Verify.run(args) do
      {:snooze, reason} -> snooze(job, reason)
      other -> other
    end
  end

  # Oban 2.24 counts snoozes in `meta["snoozed"]` without spending an
  # attempt, so an unbounded snooze would stay `scheduled` (a unique state)
  # forever and every sweep insert would conflict.
  defp snooze(%Oban.Job{meta: meta}, reason) do
    if Map.get(meta || %{}, "snoozed", 0) >= @snooze_cap,
      do: {:error, {:snooze_cap, reason}},
      else: {:snooze, @snooze_s}
  end
end
