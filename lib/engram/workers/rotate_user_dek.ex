defmodule Engram.Workers.RotateUserDek do
  @moduledoc """
  T3.7 — Oban worker variant of per-user DEK rotation.

  Args: `%{"user_id" => integer}`.

  Idempotent at the queue layer: uniqueness on `[:user_id]` collapses
  duplicate enqueues. The orchestrator itself is not idempotent
  (T4.5.1) — re-running after success will rotate again to a fresh
  version. Operators should not re-enqueue without need.

  Production-friendly variant of `Mix.Tasks.Engram.RotateUserDek`. Mix
  is preferred for short-lived staging runs (operator gets exit code).
  Oban is for production runs too long for an rpc call. No route survives
  a node restart: a run cut off halfway loses the new key (#3198).

  Return-value semantics:
  - `:ok` — rotation succeeded
  - `{:discard, :user_deleted}` — user does not exist; no retry
  - `{:discard, :half_state_pending}` — prior rotation crashed mid-attachment;
    operator must clear `attachments.dek_version_pending` + lock manually
    before retry. Retrying via Oban would generate a fresh DEK and
    irreversibly corrupt the half-rotated S3 blobs.
  - `{:discard, :rotation_disabled}`: `DEK_ROTATION_ENABLED` is not `true`
    (#3198); nothing was read or written
  - `{:snooze, 60}` — another rotation is in progress, or attachment verifies
    are pending (`RotationLock.acquire/1`); retry in 60 s
  - `:ok` after `Engram.Rebuild.hold/1`: the v5 rebuild is `on`; nothing
    written, a held copy runs once it is off
  - `{:error, reason}` — transient failure; Oban retries up to max_attempts
  - `{:discard, {:invalid_args, keys}}` — malformed job args; no retry
  """

  use Oban.Worker,
    queue: :crypto_backfill,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Crypto.UserDekRotation

  # `Jobs.longest_timeout/0` (55 min), just under the Lifeline `rescue_after` — the longest value that is
  # not dead code. Generous because this queue is operator-triggered and
  # not user-facing, so a held slot costs little.
  #
  # A kill here is survivable but not free. The note sweep is designed to
  # resume: `dek_version_pending` is written in its own transaction as a
  # crash marker before the flip, so a retry picks up where it stopped.
  # The ATTACHMENT phase is not — a crash mid-attachment leaves
  # `:half_state_pending`, which `RotationLock.acquire/1` then refuses
  # until an operator clears it by hand. The lock itself never strands:
  # it is a `pg_advisory_xact_lock`, released with its transaction.
  #
  # Note the mismatch this exposes: `RotationLock` treats a lock older
  # than 10 minutes as stale and steals it, so a rotation running longer
  # than that is already unprotected regardless of this timeout. See
  # #1496 for the timeout and #1507 for that gap.
  @impl Oban.Worker
  def timeout(_job), do: Engram.Jobs.longest_timeout()

  # While the v5 rebuild is `on`, a rotation would re-encrypt payloads the
  # pass is rewriting: wait it out, writing nothing (Task 16.4).
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}, attempt: attempt} = job)
      when is_binary(user_id) do
    Engram.Rebuild.run_or_hold(job, fn -> rotate(user_id, attempt) end)
  end

  # Tolerant fall-through for malformed args (T3.2-style guard).
  def perform(%Oban.Job{args: args}) do
    {:discard, {:invalid_args, Map.keys(args)}}
  end

  defp rotate(user_id, attempt) do
    case UserDekRotation.rotate_user(user_id) do
      :ok ->
        :ok

      {:error, :not_found} ->
        {:discard, :user_deleted}

      {:error, :half_state_pending} ->
        {:discard, :half_state_pending}

      # Off by default (#3198). Not retried: switching it on is a decision, and
      # a queued job must not start a rotation by itself afterwards.
      {:error, :rotation_disabled} ->
        {:discard, :rotation_disabled}

      # No retry helps: a person must first rewrap or restore them (#1713).
      {:error, :drift_copies_held} ->
        {:discard, :drift_copies_held}

      # Another rotation holds the lock, or attachment verifies are pending
      # (`RotationLock.acquire/1` waits for them; the drain bounds the wait).
      {:error, reason} when reason in [:rotation_in_progress, :verify_pending] ->
        :telemetry.execute(
          [:engram, :crypto, :rotate, :dek, :snoozed],
          %{count: 1, attempt: attempt},
          %{user_id: user_id, reason: reason}
        )

        {:snooze, 60}

      # No Qdrant clause: the point sweeps run after the flip and never fail
      # the rotation. (A snooze here once claimed the retry "resumes
      # idempotently"; it does not. Once `sweep_notes` ran, the notes are
      # under this attempt's unsaved DEK and a retry mints another: #1507.)
      {:error, reason} ->
        {:error, reason}
    end
  end
end
