defmodule Engram.Workers.RotateUserDek do
  @moduledoc """
  T3.7 — Oban worker variant of per-user DEK rotation.

  Args: `%{"user_id" => uuid}`, plus `"resume" => true` on a job that may
  only finish a rotation, never start one. A job gets that mark in the
  transaction that starts its rotation, so a retry, a later slice or a rescue
  by Lifeline after another job finished it cannot rotate the user again.

  Idempotent at the queue layer: uniqueness on `[:user_id]` collapses
  duplicate enqueues. The orchestrator itself is not idempotent
  (T4.5.1) — re-running after success will rotate again to a fresh
  version. Operators should not re-enqueue without need.

  Production-friendly variant of `Mix.Tasks.Engram.RotateUserDek`. Mix
  is preferred for short-lived staging runs (operator gets exit code).
  Oban is for production runs too long for an rpc call. A run that is cut off is
  resumed by the next one, under the key it saved.

  Works in slices of 5 minutes, one snoozed job. A node that is stopping ends
  the slice early, so after a deploy the next node goes on at once.

  A killed job stays `executing` for up to an hour, and its user is locked out
  meanwhile. So the transaction that takes the lock also queues a standby
  (`"resume"`), which looks every 2 minutes and takes over once the heartbeat
  is 10 minutes old: at most about 12 minutes after a kill, at any hour, if
  the queue has a free slot. After the rotation it finds nothing and ends.
  `queue_unfinished/0`, hourly from `Engram.Workers.ReleaseRebuildHeld`, is the
  backstop for a lost standby.

  Return-value semantics:
  - `:ok` — rotation succeeded
  - `{:discard, :user_deleted}` — user does not exist; no retry
  - `{:discard, :half_state_pending}` — a rotation by an older release was
    cut off and did not save its new key; an operator restores the database
    snapshot (runbook, "Half-state recovery"). A retry cannot open the rows
    it converted.
  - `{:discard, :rotation_disabled}`: `DEK_ROTATION_ENABLED` is not `true`
    (#3198); nothing was read or written
  - `{:discard, :rotation_taken_over}`: another run holds the rotation by now
    and finishes it
  - `{:snooze, 1}`: the slice used its time; the next one goes on from there
  - `{:discard, :rotation_in_progress}`: the rotation this job asks for is
    already running
  - `{:snooze, 120}`: a standby, and the run it stands by for is alive
  - `{:snooze, 60}`: an older release's rotation holds the lock, or attachment verifies
    are pending (`RotationLock.acquire/2`); retry in 60 s
  - `:ok` after `Engram.Rebuild.hold/1`: the v5 rebuild is `on`; nothing
    written, a held copy runs once it is off
  - `{:error, reason}` — transient failure; Oban retries up to max_attempts
  - `{:discard, {:invalid_args, keys}}` — malformed job args; no retry
  """

  use Oban.Worker,
    queue: :crypto_backfill,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query, only: [from: 2]

  alias Engram.Crypto.{RotationLock, UserDekRotation}

  @slice_ms :timer.minutes(5)
  @standby_s 120
  @max_unfinished 100

  # `Jobs.longest_timeout/0` (55 min), just under the Lifeline `rescue_after` — the longest value that is
  # not dead code. Generous because this queue is operator-triggered and
  # not user-facing, so a held slot costs little.
  #
  # A kill here loses no data: the next run resumes under the saved key, once
  # the heartbeat of this one is 10 minutes old (`RotationLock.acquire/2`).
  @impl Oban.Worker
  def timeout(_job), do: Engram.Jobs.longest_timeout()

  # While the v5 rebuild is `on`, a rotation would re-encrypt payloads the
  # pass is rewriting: wait it out, writing nothing (Task 16.4). One that has
  # started is not held: its user is locked out until it finishes.
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}} = job) when is_binary(user_id) do
    if job.args["resume"] == true or RotationLock.pending?(user_id),
      do: rotate(job, user_id),
      else: Engram.Rebuild.run_or_hold(job, fn -> rotate(job, user_id) end)
  end

  # Tolerant fall-through for malformed args (T3.2-style guard).
  def perform(%Oban.Job{args: args}) do
    {:discard, {:invalid_args, Map.keys(args)}}
  end

  defp rotate(%Oban.Job{attempt: attempt} = job, user_id) do
    opts = [
      slice_ms: Application.get_env(:engram, :dek_rotation_slice_ms, @slice_ms),
      resume_only: job.args["resume"] == true,
      on_lock: fn ->
        :ok = mark_resume(job)
        queue_resume(user_id, @standby_s)
      end
    ]

    case UserDekRotation.rotate_user(user_id, opts) do
      :ok ->
        :ok

      :slice_over ->
        {:snooze, 1}

      # Finished by another job.
      {:error, :nothing_to_resume} ->
        :ok

      {:error, :not_found} ->
        {:discard, :user_deleted}

      {:error, :half_state_pending} ->
        {:discard, :half_state_pending}

      # Off by default (#3198). Not retried: switching it on is a decision, and
      # a queued job must not start a rotation by itself afterwards.
      {:error, :rotation_disabled} ->
        {:discard, :rotation_disabled}

      # Another run holds the rotation and finishes it. A retry of this job
      # would start a second rotation once that one is done.
      {:error, :rotation_taken_over} ->
        {:discard, :rotation_taken_over}

      # No retry helps: a person must first rewrap or restore them (#1713).
      {:error, :drift_copies_held} ->
        {:discard, :drift_copies_held}

      # Without a saved key it is an older release's rotation: wait for it.
      # With one, the rotation asked for is running and has its standby.
      {:error, :rotation_in_progress} ->
        cond do
          job.args["resume"] == true -> {:snooze, @standby_s}
          RotationLock.pending?(user_id) -> {:discard, :rotation_in_progress}
          true -> snooze(user_id, attempt, :rotation_in_progress)
        end

      # `RotationLock.acquire/3` waits for them; the drain bounds the wait.
      {:error, reason} when reason in [:verify_pending, :writes_running] ->
        snooze(user_id, attempt, reason)

      # No Qdrant clause: the point sweeps run after the flip and never fail
      # the rotation. The retry resumes under the key this run saved.
      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Queues a job that may only finish the user's rotation, unless one already
  waits. An `executing` one does not count: it may be dead.
  """
  @spec queue_resume(Ecto.UUID.t(), non_neg_integer()) :: :ok
  def queue_resume(user_id, delay_s) do
    {:ok, _} =
      %{"user_id" => user_id, "resume" => true}
      |> new(unique: Engram.Jobs.unique({__MODULE__, :resume}), schedule_in: delay_s)
      |> Oban.insert()

    :ok
  end

  @doc """
  Queues a resume for every user whose rotation has started and is not
  finished (#3198), at most #{@max_unfinished}: a backstop, for a standby that
  is gone or a rotation started without a job. Queued whether or not a run is
  live: the job finds that out from the heartbeat and leaves a live one alone.
  """
  @spec queue_unfinished() :: :ok
  def queue_unfinished,
    do: Enum.each(RotationLock.pending_user_ids(@max_unfinished), &queue_resume(&1, 0))

  defp snooze(user_id, attempt, reason) do
    :telemetry.execute(
      [:engram, :crypto, :rotate, :dek, :snoozed],
      %{count: 1, attempt: attempt},
      %{user_id: user_id, reason: reason}
    )

    {:snooze, 60}
  end

  # On the stored job: Oban runs the next attempt from the row, and a snooze
  # or a retry leaves its args alone. No row (a job run by hand): nothing.
  defp mark_resume(%Oban.Job{id: nil}), do: :ok

  defp mark_resume(%Oban.Job{id: id, args: args}) do
    _ =
      Engram.Repo.update_all(from(j in Oban.Job, where: j.id == ^id),
        set: [args: Map.put(args, "resume", true)]
      )

    :ok
  end
end
