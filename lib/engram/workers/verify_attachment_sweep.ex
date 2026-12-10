defmodule Engram.Workers.VerifyAttachmentSweep do
  @moduledoc """
  Every #{div(300, 60)} minutes (`Engram.Attachments.Verify.sweep/1`): reports the
  age of the oldest live attachment whose verify is pending (alert past 75
  minutes), re-enqueues every pending row older than that, and gives a row
  up after #{Engram.Attachments.Verify.give_up_after()} counted re-enqueues.
  Cross-tenant, so it reads as the maintenance role (under `engram_app` with
  no tenant, RLS would hide every row and the alert would never fire).

  A chain, not a 5-minute cron entry: every 5-minute slot of the hour is
  already held by another cron (`ObanCronTest` keeps entries off shared
  minutes). Each run schedules the next one 5 minutes out; the hourly cron
  entry restarts a lost chain. The flag kill switch does not stop it:
  pending rows still resolve.
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Attachments.Verify
  alias Engram.Repo

  @every_s 300

  # 50 s of paging plus the alert read.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    result =
      Repo.maintenance_only(
        "VerifyAttachmentSweep",
        "attachments would read 0 rows",
        fn -> {:ok, Verify.sweep()} end
      )

    _ = %{} |> new(schedule_in: @every_s) |> Oban.insert()

    case result do
      {:ok, _stats} -> :ok
      err -> err
    end
  end
end
