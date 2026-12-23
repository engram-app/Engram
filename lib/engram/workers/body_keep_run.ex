defmodule Engram.Workers.BodyKeepRun do
  @moduledoc """
  Runs `Engram.Notes.BodyKeep` over every note, once per flip of the
  flags-only `body_keep` key (#3035): `dry_run` counts what `on` would copy
  into version history, `off` (the default) stops and forgets a run.

  As `Engram.Workers.BodyDriftAuditRun`: a cron tick (:30 of every hour but 10
  UTC) starts it on a worker node, one at a time fleet-wide, in 20 s hops of
  one snoozed job, its counts and cursor in `Engram.Maintenance.Cursor`. A
  deploy resumes it. A hop killed half way walks its notes again: what it had
  copied then counts as `already_saved`, not `saved`, and nothing is copied
  twice. A finished run is not repeated; a changed flag value starts the new
  mode from the first note. The flag is read after every note.

  Loki: `body keep started`, `body keep progress` (each hop), then `body keep
  done` or `body keep stopped`, with `mode` and the counts. Never a text,
  title, path or raw id.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Backfill.PacedChain
  alias Engram.DataMigration
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.BodyKeep
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags

  require Logger

  @cursor "body_keep"
  @event [:engram, :notes, :body_keep]
  @hop_ms 20_000
  @gap_s 10

  @doc "The measurements of `[:engram, :notes, :body_keep]`, each a gauge."
  @spec measurements() :: [:completed | :dry_run | :started_at_unix | BodyKeep.count(), ...]
  def measurements,
    do: [:completed, :dry_run, :started_at_unix | BodyKeep.counts()]

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  # Options are `BodyKeep.advance/3`'s, plus `:hop_ms`.
  def run(opts \\ []) do
    row = Cursor.get(@cursor)

    case {flag(), row} do
      {:unknown, %{"state" => "running"}} -> {:snooze, @gap_s}
      {:unknown, _row} -> :ok
      {"off", nil} -> :ok
      {"off", row} -> forget(row)
      {mode, %{"mode" => mode, "state" => "done"}} -> emit(row)
      {mode, %{"mode" => mode}} -> hop(row, opts)
      {mode, nil} -> mode |> start() |> hop(opts)
      {mode, other} -> with :ok <- forget(other), do: mode |> start() |> hop(opts)
    end
  end

  # A node that has not loaded its flags has not seen "off".
  defp flag do
    case ServiceConfig.get(:body_keep, "off") do
      mode when mode in ["dry_run", "on"] -> mode
      _off -> if Flags.configured?() and not Flags.loaded?(), do: :unknown, else: "off"
    end
  end

  defp start(mode) do
    row =
      store(%{
        "mode" => mode,
        "state" => "running",
        "run_id" => Ecto.UUID.generate(),
        "started_at" => System.system_time(:second),
        "snapshot" => BodyKeep.new()
      })

    log("started", row)
    row
  end

  defp hop(%{"mode" => mode} = row, opts) do
    {hop_ms, opts} = Keyword.pop(opts, :hop_ms, @hop_ms)
    deadline = PacedChain.deadline(hop_ms)

    hooks = [
      continue?: fn -> flag() == mode end,
      stop?: fn -> PacedChain.past?(deadline) end
    ]

    case BodyKeep.advance(row["snapshot"], mode(mode), hooks ++ opts) do
      {:walked, snapshot} ->
        row = %{row | "snapshot" => snapshot, "state" => "done"}
        # Before it is stored: a crash between the two repeats the line.
        log("done", row)
        row |> store() |> emit()

      {:stopped, snapshot} ->
        row = store(%{row | "snapshot" => snapshot})
        log("progress", row)
        :ok = emit(row)
        {:snooze, @gap_s}

      {:error, reason} ->
        Logger.error(
          "body keep cannot run",
          Metadata.with_category(:error, :data, reason: reason)
        )

        {:cancel, reason}
    end
  end

  defp mode("dry_run"), do: :dry_run
  defp mode("on"), do: :on

  defp store(row) do
    :ok = Cursor.put(@cursor, row)
    row
  end

  # The forgotten result must not read as the next run's.
  defp forget(row) do
    log(if(row["state"] == "done", do: "re-armed", else: "stopped"), row)
    :ok = emit(%{row | "state" => "running"})
    Cursor.reset(@cursor)
  end

  defp emit(%{"snapshot" => snapshot} = row) do
    counts =
      Map.new(measurements(), fn
        :completed -> {:completed, if(row["state"] == "done", do: 1, else: 0)}
        :dry_run -> {:dry_run, if(row["mode"] == "dry_run", do: 1, else: 0)}
        :started_at_unix -> {:started_at_unix, row["started_at"]}
        key -> {key, Map.fetch!(snapshot, to_string(key))}
      end)

    :telemetry.execute(@event, counts, %{})
  end

  defp log(what, %{"snapshot" => snapshot} = row) do
    counts = for key <- BodyKeep.counts(), do: {key, Map.fetch!(snapshot, to_string(key))}

    Logger.info(
      "body keep #{what}",
      DataMigration.progress_metadata(
        [
          mode: row["mode"],
          run_id: row["run_id"],
          started_at: row["started_at"] |> DateTime.from_unix!() |> DateTime.to_iso8601(),
          why: tally(snapshot["why"]),
          not_saved_why: tally(snapshot["not_saved_why"])
        ] ++ counts
      )
    )
  end

  defp tally(counts),
    do: counts |> Enum.sort() |> Enum.map_join(" ", fn {k, n} -> "#{k}=#{n}" end)
end
