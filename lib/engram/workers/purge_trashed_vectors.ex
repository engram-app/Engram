defmodule Engram.Workers.PurgeTrashedVectors do
  @moduledoc """
  Removes the vectors and chunk rows of ONE owner's trashed notes once they
  have waited `trashed_vectors_keep_hours` (`Engram.Indexing.TrashedVectors`),
  then schedules itself for the owner's next ones.

  `DeleteNoteIndex` schedules it (`arm/1`) for each note it leaves the vectors
  of. The job names no note: it reads what is due when it runs. So a note
  restored meanwhile is not there, one deleted again waits from its LAST
  delete, and after the flag goes to 0 a waiting job removes what is left:
  `OrphanSweep` runs `pull_forward/0` once a day, so none waits out an old,
  longer wait.

  A page is at most `@page_notes` notes and about `@page_points` points:
  delete calls by point id, then one transaction for the rows
  (`Indexing.delete_trashed_index/3`). `@budget_ms` a run, then to the back of
  the `cleanup` queue. An owner has at most one run an hour, so notes deleted
  one by one go together, up to an hour late.

  A Qdrant outage snoozes; any other failure is Oban's to retry. Backstop: a
  lost or discarded job, or a rollback to a release without this worker, leaves
  trashed notes with chunk rows, which `OrphanSweep` gives a `DeleteNoteIndex`.
  """
  use Oban.Worker, queue: :cleanup, max_attempts: 5

  import Ecto.Query

  alias Engram.Cache
  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.Indexing.TrashedVectors
  alias Engram.Jobs
  alias Engram.Logger.Metadata
  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.Vector.Qdrant

  require Logger

  @read_notes 1_000
  @page_notes 100
  @page_points 5_000
  @budget_ms :timer.seconds(30)
  @min_gap_s 3600
  @unsettled_snooze_s 60

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}}) do
    if TrashedVectors.settled?(), do: run(user_id), else: {:snooze, @unsettled_snooze_s}
  end

  @doc """
  Makes sure `user_id` has a pending job for a note trashed now. One look per
  owner, node and five minutes (`Engram.Cache`), so a folder delete does not
  ask once per note. A job that runs inside those minutes forgets the look
  before it reads what is left (`schedule_next/1`), so a later delete looks
  again.
  """
  @spec arm(Ecto.UUID.t()) :: :ok
  def arm(user_id) do
    Cache.fetch(:trashed_vectors_armed, user_id, fn ->
      # A minute past the wait, so a bulk delete's notes are all due.
      wait_s = TrashedVectors.keep_hours() * 3600 + 60
      Jobs.schedule_for_user(__MODULE__, user_id, DateTime.add(DateTime.utc_now(), wait_s))
    end)
  end

  @doc """
  Starts within a minute every job set for later than today's wait allows: the
  flag was turned down or off after it was scheduled. Each removes what is due
  and schedules its own successor. Returns how many it moved; none while the
  flag's real value is unknown.
  """
  @spec pull_forward() :: non_neg_integer()
  def pull_forward do
    if TrashedVectors.settled?() do
      now = DateTime.utc_now()
      latest = DateTime.add(now, TrashedVectors.keep_hours() * 3600 + @min_gap_s)

      {moved, _} =
        from(j in Oban.Job,
          where:
            j.worker == ^inspect(__MODULE__) and j.state == "scheduled" and
              j.scheduled_at > ^latest
        )
        |> Repo.update_all(set: [scheduled_at: DateTime.add(now, 60)])

      moved
    else
      0
    end
  end

  @doc false
  def run(user_id, budget_ms \\ @budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms

    case drain(user_id, TrashedVectors.cutoff(), deadline, 0) do
      {:done, removed} ->
        log(removed)
        schedule_next(user_id)

      {:more, removed} ->
        log(removed)
        {:snooze, 1}

      {:error, reason} = error ->
        if HardDelete.index_outage?(reason), do: Qdrant.transient_snooze(), else: error
    end
  end

  # A removed note has no rows, so it leaves `due/2`: each read starts at the
  # front.
  defp drain(user_id, cutoff, deadline, removed) do
    case due(user_id, cutoff) do
      [] -> {:done, removed}
      notes -> notes |> pages() |> remove_pages(user_id, cutoff, deadline, removed)
    end
  end

  defp remove_pages([], user_id, cutoff, deadline, removed),
    do: drain(user_id, cutoff, deadline, removed)

  defp remove_pages([page | rest], user_id, cutoff, deadline, removed) do
    with {:ok, n} <- Indexing.delete_trashed_index(user_id, page, cutoff) do
      if System.monotonic_time(:millisecond) >= deadline,
        do: {:more, removed + n},
        else: remove_pages(rest, user_id, cutoff, deadline, removed + n)
    end
  end

  # A note over `@page_points` goes alone.
  defp pages(notes) do
    Enum.chunk_while(
      notes,
      {[], 0},
      fn {id, points}, {page, total} ->
        if page != [] and (length(page) == @page_notes or total + points > @page_points),
          do: {:cont, page, {[id], points}},
          else: {:cont, {[id | page], total + points}}
      end,
      fn {page, _total} -> {:cont, page, nil} end
    )
  end

  # `{id, points}` of the owner's oldest due notes that still have chunk rows.
  defp due(user_id, cutoff) do
    from([n, c] in indexed_trash(user_id),
      where: n.deleted_at <= ^cutoff,
      order_by: n.deleted_at,
      limit: @read_notes,
      select: {n.id, c.n}
    )
    |> read(user_id)
  end

  defp indexed_trash(user_id) do
    from(n in HardDelete.user_trashed(),
      as: :note,
      inner_lateral_join: c in subquery(ChunkRows.note_count(:note)),
      on: true,
      where: n.user_id == ^user_id and c.n > 0
    )
  end

  defp read(query, user_id), do: Repo.with_tenant!(user_id, fn -> Repo.all(query) end)

  # Forgets `arm/1`'s look BEFORE the read: a note trashed before the read is
  # found by it, one trashed after makes its own look. Otherwise a note restored
  # before this run and deleted again inside the five minutes has no job.
  defp schedule_next(user_id) do
    :ok = Cache.evict(:trashed_vectors_armed, user_id)

    from(n in indexed_trash(user_id), order_by: n.deleted_at, limit: 1, select: n.deleted_at)
    |> read(user_id)
    |> case do
      [] ->
        :ok

      [oldest] ->
        due_at = DateTime.add(oldest, TrashedVectors.keep_hours() * 3600 + 60)
        soonest = DateTime.add(DateTime.utc_now(), @min_gap_s)
        Jobs.schedule_for_user(__MODULE__, user_id, Enum.max([due_at, soonest], DateTime))
    end
  end

  defp log(0), do: :ok

  defp log(removed) do
    Logger.info(
      "trashed vectors removed",
      Metadata.with_category(:info, :oban, total_count: removed)
    )
  end
end
