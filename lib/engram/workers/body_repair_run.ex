defmodule Engram.Workers.BodyRepairRun do
  @moduledoc """
  Runs `Engram.Notes.BodyRepair` on the notes the flags-only key
  `body_repair_notes` lists, in the mode `body_repair` names: `dry_run` logs the
  facts of each, `on` repairs, `undo` puts the replaced text back, `off` (the
  default) stops. Once per change of either key; `off` lets the same pair run
  again.

  It shares the tick of `Engram.Workers.BodyDriftAuditRun`, which queues it
  (`wake/0`): the cron table has no free minute. One job, one at a time
  fleet-wide. A list holds hashed ids, so it walks the notes
  (`Engram.Notes.NoteWalk`) and opens only the listed ones, in 20 s hops of one
  snoozed job, its place in `Engram.Maintenance.Cursor`. A deploy resumes it; a
  hop killed half way walks its notes again, and a note it had repaired then
  counts `same`. Not `Engram.Notes.NoteRun`: that runs a flag of two modes, and
  this order is a mode of three with a list.

  Loki, all with `mode`: one `body repair note` line per listed note, with its
  `outcome` and, where its copies differ, the facts; `body repair progress` each
  hop; then `body repair done` with the outcomes counted. A listed hash with no
  line counts there as `not_found`.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Backfill.PacedChain
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.{BodyRepair, NoteWalk}
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags

  require Logger

  @cursor "body_repair"
  @page 1_000
  @hop_ms 20_000
  @gap_s 10
  @walk %{
    label: "body repair",
    counts: [:met, :gone, :not_listed, :failed],
    failed: :failed,
    failed_line: "failed",
    whys: %{failed: :why}
  }
  @modes %{"dry_run" => :dry_run, "on" => :on, "undo" => :undo}

  @doc "Queues a run when the flags ask for one that has not been done."
  @spec wake() :: :ok
  def wake do
    if order() in [:unknown, done(Cursor.get(@cursor))] do
      :ok
    else
      {:ok, _} = Oban.insert(new(%{}))
      :ok
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  # Options: those of `NoteWalk.advance/4`, plus `:hop_ms`.
  def run(opts \\ []) do
    row = Cursor.get(@cursor)

    case order() do
      :unknown -> :ok
      :off -> if row, do: Cursor.reset(@cursor), else: :ok
      order -> if done(row) == order, do: :ok, else: hop(order, place(row, order), opts)
    end
  end

  # `{mode, list}`, `:off`, or `:unknown` on a node that has not loaded its flags.
  defp order do
    mode = ServiceConfig.get(:body_repair, "off")
    list = ServiceConfig.get(:body_repair_notes, [])

    cond do
      is_map_key(@modes, mode) and list != [] -> {mode, list}
      Flags.configured?() and not Flags.loaded?() -> :unknown
      true -> :off
    end
  end

  # The order the finished run had, `:off` with no run.
  defp done(nil), do: :off
  defp done(%{"state" => "done", "mode" => mode, "notes" => list}), do: {mode, list}
  defp done(_running), do: nil

  # Where the run of `order` is. Another order starts at the first note.
  defp place(%{"mode" => mode, "notes" => list, "snapshot" => snapshot}, {mode, list}),
    do: snapshot

  defp place(_row, _order), do: NoteWalk.new(@walk)

  defp hop({mode, list} = order, snapshot, opts) do
    {:ok, entries} = BodyRepair.parse(list)
    listed = Map.new(entries, &{&1.hmac, &1})
    {hop_ms, opts} = Keyword.pop(opts, :hop_ms, @hop_ms)
    deadline = PacedChain.deadline(hop_ms)

    # Both asked after every note.
    hooks = [
      continue?: fn -> order() == order end,
      stop?: fn -> PacedChain.past?(deadline) end
    ]

    note = fn user, vault, id -> note(mode, listed[HMAC.hash_id(id)], user, vault, id) end

    case NoteWalk.advance(@walk, snapshot, note, hooks ++ Keyword.put_new(opts, :batch, @page)) do
      {:walked, snapshot} ->
        log("done", mode, outcomes: Metadata.labels(outcomes(snapshot, map_size(listed))))
        store(order, "done", snapshot)

      {:stopped, snapshot} ->
        log("progress", mode, outcomes: Metadata.labels(outcomes(snapshot, nil)))
        :ok = store(order, "running", snapshot)
        {:snooze, @gap_s}

      {:error, reason} ->
        Logger.error(
          "body repair cannot run",
          Metadata.with_category(:error, :data, reason: reason)
        )

        {:cancel, reason}
    end
  end

  defp note(_mode, nil, _user, _vault, _id), do: :not_listed

  defp note(mode, entry, user, vault, id) do
    {outcome, facts} = BodyRepair.run(user, vault, id, entry, @modes[mode])
    log("note", mode, [note_hmac: entry.hmac, outcome: outcome] ++ facts)
    outcome
  end

  # What became of the listed notes. `listed`: how many there are, once every
  # note was met.
  defp outcomes(snapshot, listed) do
    counts =
      for {name, n} when is_integer(n) and n > 0 <- snapshot,
          name not in ["met", "gone", "not_listed"],
          into: %{},
          do: {name, n}

    missing = if listed, do: listed - Enum.sum(Map.values(counts)), else: 0
    if missing > 0, do: Map.update(counts, "not_found", missing, &(&1 + missing)), else: counts
  end

  defp store({mode, list}, state, snapshot) do
    Cursor.put(@cursor, %{
      "mode" => mode,
      "notes" => list,
      "state" => state,
      "snapshot" => snapshot
    })
  end

  defp log(what, mode, metadata) do
    Logger.info(
      "body repair #{what}",
      Metadata.with_category(:info, :data, [mode: mode] ++ metadata) |> Metadata.ship_to_loki()
    )
  end
end
