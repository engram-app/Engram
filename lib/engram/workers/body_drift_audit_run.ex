defmodule Engram.Workers.BodyDriftAuditRun do
  @moduledoc """
  Runs the read-only `Engram.Notes.BodyDriftAudit` over every note, live
  and trashed, once
  per flip of the flags-only `body_drift_audit` key (Engram#3035): prod has no
  rpc access, so a reviewed flags PR is the trigger. Default off.

  ## One run per flip

  The cron entry (:37 of every hour but 10 UTC) starts it, so within the hour
  of the flag going on, two around 10:37.
  Jobs run on worker nodes only (web runs no queues), one at a time fleet-wide
  (`unique`, any incomplete state). The run's state is one row,
  `body_drift_audit` in `Engram.Maintenance.Cursor`:

    * none: armed. The next tick with the flag on starts a run.
    * `running`: the cumulative counts and the `last_id` cursor.
    * `done`: the result. Ticks only repeat its metrics (a gauge dies with its
      node), they never scan again.

  Flag off deletes the row, which stops and forgets a running run and re-arms
  a done one. A done run is re-armed only by a tick that sees "off", so leave
  the flag off until that tick logs `body drift audit re-armed` (and drops
  `completed` to 0) before turning it on again. A node that has not loaded
  its flags yet (`Flags.loaded?/0`) has not seen "off" and touches nothing.

  ## Hops and restarts

  A hop scans for 20 s (under Oban's 45 s shutdown grace), stores its
  snapshot, and snoozes the same job 10 s. So a deploy or a restart RESUMES
  from the last snapshot. A hop killed half way stored nothing: its pages are
  scanned again from the previous cursor with the previous counts, so no note
  is counted twice or missed. Its job is rescued by Oban's Lifeline (up to an
  hour later). The flag is read after every note.

  A row an older build stored without this build's gates cannot say they
  passed: it is dropped (`stopped` with `result=older_build`, or `re-armed`)
  and, with the flag on, the audit starts over.

  ## Reading the result

  Log lines (Loki): `body drift audit started`, `... progress` (per 1,000
  notes), then exactly one ending: `... done` with `result=completed`, or
  `... stopped` with `result=flag_off`. `started` and the ending carry the
  run's own `run_id` and `started_at`. Metrics:
  `engram_prom_ex_notes_body_audit_*`. A run that died has `started`, no
  ending, and `body_audit_completed` 0 (or no series). It passed when it
  completed with `unexplained`, `tail_unexplained`, `canvas_blank_with_body`,
  the four `frontmatter_lost_*`, `errors` (unreadable) and
  `null_state_with_content` 0, the same gates with `trashed_` in front 0, and
  `unmet` and `counted_under_pressure` 0 (every note there at the start was
  met, and that count can be trusted). A result without the
  `trashed_*` counts is an older build's and proves nothing about the trash
  (not enough to drop `content_ct`). Each of those gates logs its first notes
  as `body drift audit mismatch`, HMAC'd.

  ## Leftover properties, a switch of their own

  With the flags-only `body_audit_leftovers` key on too, a run also counts
  leftover properties (`Engram.Notes.LeftoverProperties`): a finding, not part
  of the pass. Off (the default) a run is the plain audit: no work, no
  `leftover_*` in the log line, the row or the metrics
  (`engram_prom_ex_notes_body_audit_leftovers_*`). Absent means not counted.

  Whether a run counts them is fixed when it starts and stored in its row:

    * turned on: a row without them is dropped (`re-armed`, or `stopped` with
      `result=leftovers_on`) and the audit starts over, counting. So turn it on
      only once every worker runs a build that knows it.
    * turned off: the row loses them at the next hop or tick. The audit's own
      result stands or goes on, and nothing starts over.

  Counts and HMAC'd ids only. The raw cursor stays in the state row.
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
  alias Engram.Notes.{BodyDriftAudit, LeftoverProperties}
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Workers.BodyRepairRun

  require Logger

  @cursor "body_drift_audit"
  @event [:engram, :notes, :body_audit]
  @reason_event [:engram, :notes, :body_audit_reason]
  @leftover_event [:engram, :notes, :body_audit_leftovers]
  @hop_ms 20_000
  @gap_s 10

  # `trashed_<name>`: the same count over the trashed notes.
  @trashed Map.new(
             ~w(frontmatter_quotes_only scanned total no_body state_only unexplained tail_unexplained canvas_blank_with_body
                frontmatter_lost_comment frontmatter_lost_repeated_key
                frontmatter_lost_number_text frontmatter_lost_other_text
                null_state_with_content errors)a ++ BodyDriftAudit.at_risk_counts(),
             &{:"trashed_#{&1}", &1}
           )

  @doc "The measurements of `[:engram, :notes, :body_audit]`, each a gauge."
  # No @spec: dialyzer's :underspecs flags `[atom()]` against the literal list.
  def measurements,
    do:
      ~w(total total_end met unmet counted_under_pressure gone live scanned compared matched mismatched unexplained tail tail_unexplained tail_only
         state_only not_projectable empty canvas_blank_with_body
         frontmatter_quotes_only
         frontmatter_lost_comment
         frontmatter_lost_repeated_key frontmatter_lost_number_text
         frontmatter_lost_other_text null_state_with_content errors
         completed started_at_unix)a ++
        BodyDriftAudit.at_risk_counts() ++ Map.keys(@trashed)

  @doc "The measurements of `[:engram, :notes, :body_audit_leftovers]`, each a gauge."
  # No @spec, same reason as `measurements/0`.
  def leftover_measurements, do: [:completed | LeftoverProperties.measurements()]

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    # Its tick is this one: no cron minute is free.
    :ok = BodyRepairRun.wake()
    run()
  end

  @doc false
  # Options are `BodyDriftAudit.advance/2`'s, plus `:hop_ms`.
  def run(opts \\ []) do
    flag = flag()

    case {flag, row(flag)} do
      {:on, %{"state" => "done"} = row} -> emit(row, 1)
      {:on, row} -> hop(row || start(), opts)
      {:off, nil} -> :ok
      {:off, row} -> reset(row)
      {:unknown, %{"state" => "running"}} -> {:snooze, @gap_s}
      {:unknown, _row} -> :ok
    end
  end

  # A node that does not know the flag yet touches nothing, an old row included.
  defp row(flag) do
    row = Cursor.get(@cursor)

    cond do
      row == nil or flag == :unknown ->
        row

      not BodyDriftAudit.complete?(row["snapshot"]) ->
        # The counts it lacks as 0, only to withdraw it as any other row.
        :ok =
          row
          |> Map.update!("snapshot", &filled/1)
          |> reset(:older_build)

        nil

      true ->
        switched(
          row,
          flag,
          flag(:body_audit_leftovers),
          BodyDriftAudit.leftovers?(row["snapshot"])
        )
    end
  end

  # The row as the leftovers switch wants it.
  defp switched(row, :on, :on, false) do
    :ok = reset(row, :leftovers_on)
    nil
  end

  defp switched(row, _flag, :off, true),
    do: store(row, row["state"], BodyDriftAudit.drop_leftovers(row["snapshot"]))

  defp switched(row, _flag, _switch, _counted?), do: row

  defp filled(snapshot) do
    Map.merge(BodyDriftAudit.new(), snapshot, fn
      "trashed", zeros, stored -> Map.merge(zeros, stored)
      _key, _zero, stored -> stored
    end)
  end

  defp flag(key \\ :body_drift_audit) do
    cond do
      ServiceConfig.get(key, false) == true -> :on
      Flags.configured?() and not Flags.loaded?() -> :unknown
      true -> :off
    end
  end

  # Stored before the first page, so a run that dies at once still shows as
  # running, and logs `started` once.
  defp start do
    row =
      store(
        %{"run_id" => Ecto.UUID.generate(), "started_at" => System.system_time(:second)},
        "running",
        BodyDriftAudit.new(leftovers: flag(:body_audit_leftovers) == :on)
      )

    Logger.info("body drift audit started", DataMigration.progress_metadata(run_meta(row)))
    :ok = emit(row, 0)
    row
  end

  # Tells one run's lines from another's (the audit runs again on each flip).
  defp run_meta(%{"run_id" => id, "started_at" => at}),
    do: [run_id: id, started_at: at |> DateTime.from_unix!() |> DateTime.to_iso8601()]

  defp hop(row, opts) do
    {hop_ms, opts} = Keyword.pop(opts, :hop_ms, @hop_ms)
    deadline = PacedChain.deadline(hop_ms)

    hooks = [
      continue?: fn -> flag() == :on end,
      stop?: fn -> PacedChain.past?(deadline) end
    ]

    case BodyDriftAudit.advance(row["snapshot"], hooks ++ opts) do
      {:walked, snapshot} ->
        # Logged before it is stored: a crash between the two repeats the
        # line, never loses it.
        :ok = BodyDriftAudit.log_completed(snapshot, run_meta(row))
        emit(store(row, "done", snapshot), 1)

      {:stopped, snapshot} ->
        row = store(row, "running", snapshot)
        :ok = emit(row, 0)
        if flag() == :off, do: reset(row), else: {:snooze, @gap_s}

      {:error, reason} ->
        Logger.error(
          "body drift audit cannot run",
          Metadata.with_category(:error, :data, reason: reason)
        )

        {:cancel, reason}
    end
  end

  defp store(row, state, snapshot) do
    row = Map.merge(row, %{"state" => state, "snapshot" => snapshot})
    :ok = Cursor.put(@cursor, row)
    row
  end

  defp reset(%{"state" => state, "snapshot" => snapshot} = row, result \\ :flag_off) do
    if state == "running" do
      Logger.info(
        "body drift audit stopped",
        DataMigration.progress_metadata(
          [result: result] ++ BodyDriftAudit.counts(snapshot) ++ run_meta(row)
        )
      )
    else
      Logger.info("body drift audit re-armed", DataMigration.progress_metadata(run_meta(row)))
    end

    # The forgotten result must not read as the next run's.
    :ok = emit(row, 0)
    Cursor.reset(@cursor)
  end

  defp emit(%{"snapshot" => snapshot} = row, completed) do
    counts =
      Map.new(measurements(), fn
        :completed -> {:completed, completed}
        :started_at_unix -> {:started_at_unix, row["started_at"]}
        key when is_map_key(@trashed, key) -> {key, count(snapshot["trashed"], @trashed[key])}
        key -> {key, count(snapshot, key)}
      end)

    :telemetry.execute(@event, counts, %{})

    # No event for a run that did not count them: no series, not a 0.
    if BodyDriftAudit.leftovers?(snapshot) do
      leftovers = snapshot |> BodyDriftAudit.leftover_counts() |> Map.new()
      :telemetry.execute(@leftover_event, Map.put(leftovers, :completed, completed), %{})
    end

    # Every label each time, so one a new run no longer finds goes back to 0.
    for {scope, tally} <- [live: snapshot, trashed: snapshot["trashed"]],
        {label, tags} <- BodyDriftAudit.reason_labels() do
      count = Map.get(tally["reasons"], label, 0)
      :telemetry.execute(@reason_event, %{count: count}, Map.put(tags, :scope, scope))
    end

    :ok
  end

  defp count(snapshot, :unmet), do: BodyDriftAudit.unmet(snapshot)
  # Read from `classes`, not a count of its own: a result stored before the
  # class existed must stay complete, or the next deploy starts a new run.
  defp count(snapshot, :frontmatter_quotes_only),
    do: Map.get(snapshot["classes"], "frontmatter_quotes_only", 0)

  # The same for a result from before notes could be saved with no stored text.
  defp count(snapshot, :state_only), do: Map.get(snapshot, "state_only", 0)

  defp count(snapshot, :errors), do: BodyDriftAudit.errors(snapshot)
  defp count(snapshot, :tail), do: BodyDriftAudit.tail(snapshot)
  defp count(snapshot, :tail_unexplained), do: BodyDriftAudit.tail_unexplained(snapshot)
  defp count(snapshot, key), do: Map.fetch!(snapshot, to_string(key))
end
