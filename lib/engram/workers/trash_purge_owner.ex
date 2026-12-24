defmodule Engram.Workers.TrashPurgeOwner do
  @moduledoc """
  Erases ONE owner's trash once it is past its window (`Engram.Trash.purge_at/3`:
  28 days, 30 for deletions from before that was shortened, or the owner's
  longer restore window), then schedules itself for the owner's next expiry.

  Trashing a note schedules it, through the `DeleteNoteIndex` job every delete
  inserts in its own transaction (`arm/1`): the user's delete pays no query for
  it, and a crash cannot lose it. So the work waits for its due time instead of
  being polled for. One pending job per owner: this job's successor and the
  daily sweep are set to the owner's OLDEST trash, so a pending job is early
  enough for a later delete. `Engram.Workers.TrashPurge` finds an owner without
  one, a day before it is needed.

  Each note is STRIPPED (`Engram.Notes.HardDelete.strip_batch/3`): content,
  children, index points and version blobs gone, its `notes` row kept as a
  tombstone. The catch-up feed (`Notes.list_changes_by_seq/4`) serves deletes
  as rows past a device's cursor and the plugin applies them by path, so a
  device offline since before the delete must still find the row. `seq` is not
  bumped: a bump would re-send the delete to every device and buys nothing.
  Attachments are never touched (shared, with their own trash and GC).

  Rate: the `cleanup` queue is the throttle. `@batch` notes per transaction,
  with no pause, for at most `@budget_ms`; an owner with more left goes to the
  back of the queue, so a big delete cannot hold it from the others.

  A batch that raises is redone one note at a time, and a note that raises
  alone gets its own `Engram.Workers.TrashPurgeNote` job. A note whose index
  delete failed is retried in `@retry_s`. The run ends, to be retried then, when
  the vector store is down or when every note of a batch failed or raised: a
  systematic error must not queue a job for each of an owner's notes. Failures
  count `[:engram, :trash_purge, :failed]` (`reason`: `"raised"`,
  `"index_delete"`, `"discarded"`).

  Restore-safe and idempotent: `deleted_at` is re-checked under the row lock,
  so a note restored in between is kept and a second run finds nothing. Off
  unless the flags-only `trash_purge` key is `true`; the daily sweep restarts
  owners once it is back on.
  """
  use Oban.Worker, queue: :cleanup, max_attempts: 3

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Jobs
  alias Engram.Logger.Metadata
  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Trash
  alias Engram.Workers.TrashPurgeNote

  require Logger

  @batch 100
  @budget_ms :timer.seconds(30)
  @retry_s 3600
  @failed_event [:engram, :trash_purge, :failed]
  @none %{stripped: 0, kept: 0, failed: 0, handed_off: 0}

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}}) do
    if ServiceConfig.get(:trash_purge, false) == true, do: run(user_id), else: :ok
  end

  @doc """
  Schedules `user_id`'s purge for when something trashed now expires, unless
  one is pending (one read, the usual case). Never raises: it must not cost the
  caller its own work, and the daily sweep finds an owner this missed.
  """
  @spec arm(Ecto.UUID.t()) :: :ok
  def arm(user_id) do
    if Repo.exists?(pending(user_id)),
      do: :ok,
      else: schedule(user_id, DateTime.utc_now(), nil)
  rescue
    e ->
      Logger.warning(
        "trash_purge not scheduled, left to the daily sweep",
        Metadata.with_category(:warning, :oban, reason: Metadata.safe_reason(e))
      )

      :ok
  end

  @doc """
  Schedules `user_id`'s purge for the expiry of trash deleted at `deleted_at`
  under a `days`-day restore window, or moves a later one up to it.
  """
  @spec schedule(Ecto.UUID.t(), DateTime.t(), pos_integer() | nil, DateTime.t()) :: :ok
  def schedule(user_id, deleted_at, days, switch_at \\ Trash.switch_at()) do
    # A minute past the expiry, so a bulk delete's notes are all due.
    at = deleted_at |> Trash.purge_at(days, switch_at) |> DateTime.add(60)
    Jobs.schedule_for_user(__MODULE__, user_id, at)
  end

  @doc false
  # Asked once per trashed note, so it has an index of its own
  # (`oban_jobs_trash_purge_owner_user_id_index`). Worker and states are
  # literals: the planner cannot match a partial index to parameters.
  def pending(user_id) do
    from(j in Oban.Job,
      where:
        j.worker == "Engram.Workers.TrashPurgeOwner" and
          j.state in ["scheduled", "available", "retryable"] and
          fragment("(?->>'user_id')", j.args) == ^user_id
    )
  end

  @doc "The moment before which `user_id`'s trash may be erased at `now`."
  @spec cutoff(Ecto.UUID.t(), DateTime.t()) :: DateTime.t()
  def cutoff(user_id, now), do: Trash.purge_cutoff(now, window_days(user_id))

  @doc "Counts one purge failure (`trash_purge_failed_total{reason}`)."
  @spec count_failed(String.t()) :: :ok
  def count_failed(reason), do: :telemetry.execute(@failed_event, %{count: 1}, %{reason: reason})

  @doc false
  def run(user_id, batch \\ @batch, budget_ms \\ @budget_ms) do
    days = window_days(user_id)
    cutoff = Trash.purge_cutoff(DateTime.utc_now(), days)
    deadline = System.monotonic_time(:millisecond) + budget_ms

    {ended, skipped, counts} = drain(user_id, cutoff, batch, deadline, [], @none)
    :ok = schedule_next(ended, user_id, days, skipped, counts)

    Logger.info(
      "trash_purge stripped=#{counts.stripped} kept=#{counts.kept} " <>
        "failed=#{counts.failed} handed_off=#{counts.handed_off}",
      Metadata.with_category(:info, :oban, [])
    )

    :ok
  end

  # Batches, oldest first, until nothing is due, the time is up or a whole
  # batch failed. A stripped note leaves `user_trashed/1`, so each read starts
  # at the front of the owner's index range; `skipped` (failed, or held by
  # their own job) is what stays there.
  defp drain(user_id, cutoff, batch, deadline, skipped, counts) do
    case due(user_id, cutoff, batch, skipped) do
      [] ->
        {:drained, skipped, counts}

      notes ->
        free = notes |> Enum.map(& &1.id) |> then(&Jobs.reject_held(TrashPurgeNote, &1))
        {mine, held} = Enum.split_with(notes, &(&1.id in free))
        {done, left, outage?} = strip(user_id, mine, cutoff)

        counts = Map.merge(counts, done, fn _key, a, b -> a + b end)
        skipped = Enum.map(held, & &1.id) ++ left ++ skipped

        cond do
          outage? or (mine != [] and done.failed + done.handed_off == length(mine)) ->
            {:outage, skipped, counts}

          System.monotonic_time(:millisecond) >= deadline ->
            {:more, skipped, counts}

          true ->
            drain(user_id, cutoff, batch, deadline, skipped, counts)
        end
    end
  end

  defp due(user_id, cutoff, batch, skipped) do
    # `(user_id, deleted_at)` as a row compare: with the owner pinned it means
    # `deleted_at < cutoff`, but only `notes_trashed_user_deleted_at` takes it
    # as an index condition.
    from(n in owned(user_id, skipped),
      where:
        fragment(
          "(?, ?) < (?, ?)",
          n.user_id,
          n.deleted_at,
          type(^user_id, Ecto.UUID),
          type(^cutoff, :utc_datetime_usec)
        ),
      order_by: n.deleted_at,
      limit: ^batch,
      select: %{id: n.id, user_id: n.user_id, vault_id: n.vault_id}
    )
    |> read(user_id)
  end

  defp owned(user_id, skipped) do
    from(n in HardDelete.user_trashed(),
      where: n.user_id == ^user_id and n.id not in type(^skipped, {:array, Ecto.UUID})
    )
  end

  defp read(query, user_id), do: Repo.with_tenant!(user_id, fn -> Repo.all(query) end)

  # `{counts, ids, outage?}`: what happened, the notes left due, and whether the
  # vector store is down.
  defp strip(_user_id, [], _cutoff), do: {@none, [], false}

  defp strip(user_id, notes, cutoff) do
    {stripped, failed} = HardDelete.strip_batch(user_id, notes, cutoff)
    Enum.each(failed, fn {note, reason} -> index_delete_failed(note, reason) end)
    kept = length(notes) - length(stripped) - length(failed)

    {%{@none | stripped: length(stripped), kept: kept, failed: length(failed)},
     Enum.map(failed, fn {note, _reason} -> note.id end),
     Enum.any?(failed, fn {_note, reason} -> HardDelete.index_outage?(reason) end)}
  rescue
    # The batch rolled back. One bad note must not hold the others.
    _error -> strip_each(notes, cutoff)
  catch
    :exit, _reason -> strip_each(notes, cutoff)
  end

  defp strip_each(notes, cutoff), do: strip_each(notes, cutoff, @none, [])

  defp strip_each([], _cutoff, counts, left), do: {counts, left, false}

  defp strip_each([note | rest] = notes, cutoff, counts, left) do
    case strip_one(note, cutoff) do
      # Each further try can wait out a full timeout, so the rest fail untried.
      {:outage, reason} ->
        Enum.each(notes, &index_delete_failed(&1, reason))
        counts = Map.update!(counts, :failed, &(&1 + length(notes)))
        {counts, Enum.map(notes, & &1.id) ++ left, true}

      result ->
        left = if result in [:failed, :handed_off], do: [note.id | left], else: left
        strip_each(rest, cutoff, Map.update!(counts, result, &(&1 + 1)), left)
    end
  end

  defp strip_one(note, cutoff) do
    case HardDelete.strip_trashed(note, cutoff) do
      {:error, reason} ->
        if HardDelete.index_outage?(reason),
          do: {:outage, reason},
          else: index_delete_failed(note, reason)

      result ->
        result
    end
  rescue
    e -> hand_off(note, e)
  catch
    :exit, reason -> hand_off(note, reason)
  end

  defp index_delete_failed(note, reason) do
    log_failed("trash_purge index delete failed, retried later", note, reason)
    count_failed("index_delete")
    :failed
  end

  defp hand_off(note, error) do
    count_failed("raised")

    case Oban.insert(TrashPurgeNote.job(note)) do
      {:ok, _job} ->
        log_failed("trash_purge strip raised, handed to its own job", note, error)
        :handed_off

      {:error, _error} ->
        log_failed("trash_purge strip raised and the hand-off failed, retried later", note, error)
        :failed
    end
  end

  defp log_failed(message, note, reason) do
    Logger.warning(
      message,
      Metadata.with_category(:warning, :oban,
        note_id: note.id,
        reason: Metadata.safe_reason(reason)
      )
    )
  end

  # Time ran out: straight back in the queue, behind whoever is waiting. An
  # outage, or notes that failed: in an hour. Otherwise when the owner's oldest
  # trash left expires.
  defp schedule_next(:more, user_id, _days, _skipped, _counts), do: schedule_in(user_id, 0)

  defp schedule_next(ended, user_id, _days, _skipped, %{failed: failed})
       when ended == :outage or failed > 0,
       do: schedule_in(user_id, @retry_s)

  defp schedule_next(_ended, user_id, days, skipped, _counts) do
    from(n in owned(user_id, skipped), order_by: n.deleted_at, limit: 1, select: n.deleted_at)
    |> read(user_id)
    |> case do
      [] -> :ok
      [oldest] -> schedule(user_id, oldest, days)
    end
  end

  defp schedule_in(user_id, seconds),
    do: Jobs.schedule_for_user(__MODULE__, user_id, DateTime.add(DateTime.utc_now(), seconds))

  defp window_days(user_id) do
    case Repo.get(User, user_id) do
      %User{} = user -> Billing.trash_retention_days(user)
      nil -> nil
    end
  end
end
