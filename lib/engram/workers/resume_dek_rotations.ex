defmodule Engram.Workers.ResumeDekRotations do
  @moduledoc """
  Cron: queues a `RotateUserDek` job for every user whose key rotation has
  started and is not finished (#3198). A backstop: each rotation has a standby
  job that does this within minutes (`RotateUserDek`), so this finds work only
  when that row is gone, or when the rotation was started without a job.

  Queued whether or not a run is live: the job itself finds that out from the
  heartbeat and leaves a live one alone.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 1

  alias Engram.Crypto.RotationLock
  alias Engram.Workers.RotateUserDek

  @max_users 100

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(1)

  @impl Oban.Worker
  def perform(_job) do
    Enum.each(RotationLock.pending_user_ids(@max_users), &RotateUserDek.queue_resume(&1, 0))
  end
end
