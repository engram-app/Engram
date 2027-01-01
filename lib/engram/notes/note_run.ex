defmodule Engram.Notes.NoteRun do
  @moduledoc """
  Runs an `Engram.Notes.NoteWalk` over every note, once per flip of its flag:
  `dry_run` counts what `on` would do, `off` (the default) stops and forgets a
  run. The body of `Engram.Workers.BodyKeepRun` and
  `Engram.Workers.BodyStampBackfillRun`.

  A cron tick starts it on a worker node, one at a time fleet-wide, in 20 s
  hops of one snoozed job, its counts and cursor in
  `Engram.Maintenance.Cursor` under the flag's name. A deploy resumes it. A
  finished run is not repeated; a changed flag value starts the new mode from
  the first note. The flag is read after every note.

  `ready?` (optional) is a second condition of a mode, asked as often as the
  flag. While it is false the run waits: its progress is kept, and the first
  tick after it turns true goes on.

  Each hop logs `<label> started|progress|done|stopped|re-armed|waiting` with
  `mode` and the counts, and emits every count as a gauge. Never a text,
  title, path or raw id.
  """

  alias Engram.Backfill.PacedChain
  alias Engram.DataMigration
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.NoteWalk
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags

  require Logger

  @hop_ms 20_000
  @gap_s 10

  @type t :: %{
          required(:flag) => atom(),
          required(:event) => [atom(), ...],
          required(:walk) => module(),
          optional(:ready?) => (:dry_run | :on -> boolean())
        }

  @doc "The measurements a run of `walk` emits, each a gauge."
  @spec measurements(module()) :: [atom(), ...]
  def measurements(walk), do: [:completed, :dry_run, :started_at_unix | walk.spec().counts]

  @doc "One hop, for `perform/1`. Options: `NoteWalk.advance/4`'s, plus `:hop_ms`."
  @spec run(t(), keyword()) :: :ok | {:snooze, pos_integer()} | {:cancel, atom()}
  def run(run, opts \\ []) do
    row = Cursor.get(cursor(run))

    case {flag(run), row} do
      {:unknown, %{"state" => "running"}} -> {:snooze, @gap_s}
      {:unknown, _row} -> :ok
      {"off", nil} -> :ok
      {"off", row} -> forget(run, row)
      {mode, %{"mode" => mode, "state" => "done"}} -> emit(run, row)
      {mode, row} -> if ready?(run, mode), do: go(run, mode, row, opts), else: wait(run, mode)
    end
  end

  defp go(run, mode, %{"mode" => mode} = row, opts), do: hop(run, row, opts)
  defp go(run, mode, nil, opts), do: hop(run, start(run, mode), opts)

  defp go(run, mode, other, opts) do
    :ok = forget(run, other)
    go(run, mode, nil, opts)
  end

  defp wait(run, mode) do
    Logger.info(
      "#{run.walk.spec().label} waiting",
      DataMigration.progress_metadata(mode: mode)
    )
  end

  defp cursor(run), do: to_string(run.flag)

  # A node that has not loaded its flags has not seen "off".
  defp flag(run) do
    case ServiceConfig.get(run.flag, "off") do
      mode when mode in ["dry_run", "on"] -> mode
      _off -> if Flags.configured?() and not Flags.loaded?(), do: :unknown, else: "off"
    end
  end

  defp ready?(run, mode), do: Map.get(run, :ready?, fn _mode -> true end).(mode(mode))

  defp start(run, mode) do
    row =
      store(run, %{
        "mode" => mode,
        "state" => "running",
        "run_id" => Ecto.UUID.generate(),
        "started_at" => System.system_time(:second),
        "snapshot" => NoteWalk.new(run.walk.spec())
      })

    log(run, "started", row)
    row
  end

  defp hop(run, %{"mode" => mode} = row, opts) do
    {hop_ms, opts} = Keyword.pop(opts, :hop_ms, @hop_ms)
    deadline = PacedChain.deadline(hop_ms)

    hooks = [
      continue?: fn -> flag(run) == mode and ready?(run, mode) end,
      stop?: fn -> PacedChain.past?(deadline) end
    ]

    case run.walk.advance(row["snapshot"], mode(mode), hooks ++ opts) do
      {:walked, snapshot} ->
        row = %{row | "snapshot" => snapshot, "state" => "done"}
        # Before it is stored: a crash between the two repeats the line.
        log(run, "done", row)
        emit(run, store(run, row))

      {:stopped, snapshot} ->
        row = store(run, %{row | "snapshot" => snapshot})
        log(run, "progress", row)
        :ok = emit(run, row)
        {:snooze, @gap_s}

      {:error, reason} ->
        Logger.error(
          "#{run.walk.spec().label} cannot run",
          Metadata.with_category(:error, :data, reason: reason)
        )

        {:cancel, reason}
    end
  end

  defp mode("dry_run"), do: :dry_run
  defp mode("on"), do: :on

  defp store(run, row) do
    :ok = Cursor.put(cursor(run), row)
    row
  end

  # The forgotten result must not read as the next run's.
  defp forget(run, row) do
    log(run, if(row["state"] == "done", do: "re-armed", else: "stopped"), row)
    :ok = emit(run, %{row | "state" => "running"})
    Cursor.reset(cursor(run))
  end

  defp emit(run, %{"snapshot" => snapshot} = row) do
    counts =
      Map.new(measurements(run.walk), fn
        :completed -> {:completed, if(row["state"] == "done", do: 1, else: 0)}
        :dry_run -> {:dry_run, if(row["mode"] == "dry_run", do: 1, else: 0)}
        :started_at_unix -> {:started_at_unix, row["started_at"]}
        key -> {key, Map.fetch!(snapshot, to_string(key))}
      end)

    :telemetry.execute(run.event, counts, %{})
  end

  defp log(run, what, %{"snapshot" => snapshot} = row) do
    spec = run.walk.spec()
    counts = for key <- spec.counts, do: {key, Map.fetch!(snapshot, to_string(key))}
    whys = for key <- NoteWalk.tallies(spec), do: {key, by_reason(snapshot[to_string(key)])}

    Logger.info(
      "#{spec.label} #{what}",
      DataMigration.progress_metadata(
        [
          mode: row["mode"],
          run_id: row["run_id"],
          started_at: row["started_at"] |> DateTime.from_unix!() |> DateTime.to_iso8601()
        ] ++ whys ++ counts
      )
    )
  end

  defp by_reason(counts),
    do: counts |> Enum.sort() |> Enum.map_join(" ", fn {k, n} -> "#{k}=#{n}" end)
end
