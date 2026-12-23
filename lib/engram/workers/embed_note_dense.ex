defmodule Engram.Workers.EmbedNoteDense do
  @moduledoc """
  Oban worker: the dense (Voyage) pass of a typed edit, once the note settles.

  A typed save re-indexes the note's keyword leg at the usual settle
  (`EmbedNote` with `defer_dense`, `EmbedNote.settle_seconds/0`), sending
  nothing to Voyage: changed chunks are written keyword-only and unchanged
  ones keep their dense vectors. That pass schedules this job. It runs once
  the note has been quiet for `settle_seconds/0` (default 5 min,
  `EMBED_DENSE_SETTLE_SECONDS`), and at most `max_wait_seconds/0` (default
  30 min, `EMBED_DENSE_MAX_WAIT_SECONDS`) after the first deferred save while
  editing continues. Each keyword pass moves it out again, through the same
  debounce `EmbedNote` uses (`EmbedNote.insert_settled/2`), so a burst of
  edits costs one Voyage pass.

  No close signal: the server never learns that an editor closed a note (the
  plugin's `crdt_release` only ends idle-heal rooms, and a room's idle drain
  is itself 5 minutes), so a note embeds on quiet or on the ceiling only.

  A separate worker NAME, not a separate implementation (like
  `RebuildStaleNote`): its unique key must not collide with the pending
  keyword pass, and a node on the previous release fails it harmlessly for a
  new node to retry. The work is `EmbedNote.perform/1`: the note's content is
  indexed and its dense leg missing, which is `EmbedNote`'s dense backfill,
  metered as any edit.

  Backstop: the keyword pass stamps `embed_retry_after` past this job's
  window (`backstop_after/0`), so `ReconcileEmbeddings` leaves the note to this
  job and re-queues it only if the job is lost.
  """
  use Oban.Worker,
    queue: :embed,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query, only: [from: 2]

  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Workers.EmbedNote

  @impl Oban.Worker
  def timeout(job), do: EmbedNote.timeout(job)

  @impl Oban.Worker
  def backoff(job), do: EmbedNote.backoff(job)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"note_id" => note_id, "user_id" => user_id}} = job)
      when is_binary(user_id) do
    case quiet(note_id, user_id, job) do
      {:wait, seconds} -> {:snooze, seconds}
      :run -> EmbedNote.perform(job)
    end
  end

  def perform(%Oban.Job{} = job), do: EmbedNote.perform(job)

  # A save landed inside the settle (or one the keyword pass has not reached
  # yet): wait for quiet, never past the ceiling. A missing or trashed note
  # runs, so `EmbedNote` discards it.
  defp quiet(note_id, user_id, job) do
    at = clock(job)

    {:ok, row} =
      Repo.with_tenant(user_id, fn ->
        Repo.one(
          from(n in Note,
            where: n.id == ^note_id and n.kind == "note" and is_nil(n.deleted_at),
            select: {n.content_hash, n.embed_hash, n.updated_at}
          )
        )
      end)

    case row do
      {hash, embed_hash, updated_at} ->
        quiet_since = DateTime.add(updated_at, settle_seconds(), :second)
        quiet? = hash == embed_hash and DateTime.compare(updated_at, quiet_before(at)) != :gt
        left = DateTime.diff(ceiling(job), at, :second)

        cond do
          quiet? or left <= 0 -> :run
          hash != embed_hash -> {:wait, max(1, min(settle_seconds(), left))}
          true -> {:wait, max(1, min(DateTime.diff(quiet_since, at, :second), left))}
        end

      nil ->
        :run
    end
  end

  @doc """
  The "being edited right now" line: a note last written after this
  instant (`updated_at`) is still settling at `now`. The dense pass waits
  for it; the frontmatter normalization pass (`NormalizeFrontmatter`) skips
  notes past it.
  """
  @spec quiet_before(DateTime.t()) :: DateTime.t()
  def quiet_before(now), do: DateTime.add(now, -settle_seconds(), :second)

  @doc """
  Why this pass runs, for the embed metrics' `trigger` label: `:max_wait`
  when it reached the ceiling while the note was still being edited, else
  `:settle`. `:retry` for a re-attempt after a failure (a snooze is not one).
  """
  @spec trigger(Oban.Job.t()) :: :settle | :max_wait | :retry
  def trigger(%Oban.Job{attempt: attempt}) when attempt > 1, do: :retry

  def trigger(%Oban.Job{} = job),
    do: if(DateTime.compare(clock(job), ceiling(job)) == :lt, do: :settle, else: :max_wait)

  defp clock(%Oban.Job{attempted_at: %DateTime{} = at}), do: at
  defp clock(_job), do: DateTime.utc_now()

  # A test job built by `perform_job/2` has no `inserted_at`: no burst yet.
  defp ceiling(%Oban.Job{inserted_at: %DateTime{} = start}),
    do: DateTime.add(start, max_wait_seconds(), :second)

  defp ceiling(job), do: DateTime.add(clock(job), max_wait_seconds(), :second)

  @doc """
  Schedules (or moves) the note's dense pass to `settle_seconds/0` after
  `last_edit`, clamped to the burst's ceiling. Called by the keyword pass
  after it committed.
  """
  @spec schedule(Ecto.UUID.t(), Ecto.UUID.t(), DateTime.t() | nil, atom()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(note_id, user_id, last_edit, actor \\ :system) do
    due = DateTime.add(last_edit || DateTime.utc_now(), settle_seconds(), :second)
    at = Enum.max([due, DateTime.utc_now()], DateTime)

    # `actor`: a metric label only (`Embedders.UsageLabels`).
    %{note_id: note_id, user_id: user_id}
    |> Engram.Embedders.UsageLabels.put_job_arg(:actor, actor)
    |> new(
      scheduled_at: at,
      unique: Engram.Jobs.unique(__MODULE__, period: max_wait_seconds() + settle_seconds())
    )
    |> Engram.Notes.Enqueue.enqueue("embed_note_dense", fn changeset ->
      EmbedNote.insert_settled(changeset, fn _changeset -> max_wait_seconds() end)
    end)
  end

  @doc """
  The `embed_retry_after` a keyword-only pass stamps: past the longest this
  job can wait, so the reconcile sweep re-queues the dense leg only if this
  job was lost.
  """
  @spec backstop_after() :: DateTime.t()
  def backstop_after,
    do: DateTime.add(DateTime.utc_now(), max_wait_seconds() + settle_seconds(), :second)

  @doc "Seconds a note must sit unedited before its dense pass (default 300)."
  @spec settle_seconds() :: pos_integer()
  def settle_seconds, do: Application.get_env(:engram, :embed_dense_settle_seconds, 300)

  @doc "The longest a continuously edited note waits for its dense pass (default 1800)."
  @spec max_wait_seconds() :: pos_integer()
  def max_wait_seconds,
    do: max(Application.get_env(:engram, :embed_dense_max_wait_seconds, 1_800), settle_seconds())
end
