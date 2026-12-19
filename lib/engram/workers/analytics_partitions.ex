defmodule Engram.Workers.AnalyticsPartitions do
  @moduledoc """
  Daily cron (plus one run per boot): creates the next months of
  `analytics_events` partitions ahead of time through the SECURITY DEFINER
  function `analytics_events_create_partitions/2` (owned by
  `engram_analytics_owner`, EXECUTE for `engram_maintenance` only; spec
  2026-12-16, section 4). The owner needs its own USAGE on `public`, granted
  by `Engram.Release`: prod's PUBLIC has none. It never drops anything.

  A no-op until the table is partitioned (the function returns `(0, -1)`), but
  shipped before the swap so every rollback target keeps creating months.
  Logs `analytics_partitions created=<n> months_ahead=<n>` and emits
  `[:engram, :analytics, :partitions]` with `months_ahead` (0..3).
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Workers.AnalyticsEventsPrune

  require Logger

  @ahead 3

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case run() do
      {:ok, created, months_ahead} ->
        Logger.info(
          "analytics_partitions created=#{created} months_ahead=#{months_ahead}",
          Metadata.with_category(:info, :oban, [])
        )

        :telemetry.execute([:engram, :analytics, :partitions], %{months_ahead: months_ahead}, %{})
        :ok
    end
  end

  @doc "Calls the create function; returns `{:ok, created, months_ahead}`."
  def run(ahead \\ @ahead) do
    %{rows: [[created, months_ahead]]} =
      Repo.maintenance().query!(
        "SELECT created, months_ahead FROM public.analytics_events_create_partitions($1, $2)",
        [ahead, AnalyticsEventsPrune.raw_events()]
      )

    {:ok, created, months_ahead}
  end
end
