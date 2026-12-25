defmodule Mix.Tasks.Engram.RotateUserDek do
  @shortdoc "Rotate one user's DEK, re-encrypting all their data under a fresh key"

  @moduledoc """
  T3.7 — operator entry point for per-user DEK rotation.

  > **WARNING: Local / staging only** — `Mix.Task` is unavailable in production
  > release containers. For production rotation use the Oban worker
  > (`Engram.Workers.RotateUserDek.new/1`) or release rpc
  > (`bin/engram rpc 'Engram.Crypto.UserDekRotation.rotate_user(<ID>)'`).

  ## Usage

      mix engram.rotate_user_dek --user-id 018f4cdb-d6a7-7c92-9f2e-cf6cb7c54f10

  Synchronous: blocks until the user's data is fully re-encrypted under
  a new DEK. The user is read+write locked for the duration; clients
  receive HTTP 503 + `Retry-After: 60`.

  The new dek_version is chosen internally (`current + 1`). Operators
  do not specify a target — re-running rotates again to a fresh
  version. See runbook in
  `docs/context/encryption-operations.md` § T3.7.4.

  ## Pre-flight checklist

  1. Confirm no other rotation is in flight:
       SELECT id FROM users WHERE dek_rotation_locked_at IS NOT NULL;

  2. Capture current dek_version (rollback reference):
       SELECT id, dek_version FROM users WHERE id = :user_id;

  3. Run the command. Watch telemetry
     `engram.crypto.rotate.dek.count` (`status=ok`/`failed`).

  ## Exit codes

  - `0` — rotation complete
  - `1` — rotation FAILED — investigate before retry
  - `2`: busy: another run is live or stopped under 10 minutes ago, or the user
    is saving; run again later
    (runbook T3.7.4, "A run that stopped")
  - `3` — user not found
  - `4` — FATAL: user deleted during rotation; data state may be inconsistent — investigate before retry
  - `5`: FATAL: a rotation by an older release was cut off and its new key was
    not saved; rows it converted are under a lost key. Do not clear the lock or
    retry: restore the database snapshot (runbook, "Half-state recovery")
  - `6` — attachment verifies are pending (direct-to-S3 uploads); the rotation
    waits for them. Retry in a minute; after 10 minutes the user's direct
    uploads drain to the server route so they finish.
  - `7` — refused, nothing changed: the user has `origin = 'drift'` history
    versions, which a rotation would make unreadable (#1713).
  - `8`: refused, nothing changed: `DEK_ROTATION_ENABLED` is not `true` (#3198).

  ## After a rotation

  An attachment whose direct upload failed or was given up before the
  rotation (`verified = false`) keeps its hash under the old key, so it can
  never be re-verified: only a new upload of the file replaces it. The task
  lists how many such rows the user has (`mix engram.reverify_attachments`
  marks them `needs_reupload`).
  """

  use Mix.Task

  alias Engram.Crypto.UserDekRotation

  @switches [user_id: :string]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, _, _} = OptionParser.parse(args, switches: @switches)
    user_id = Keyword.fetch!(opts, :user_id)

    IO.puts("rotating DEK for user_id=#{user_id}...")

    case UserDekRotation.rotate_user(user_id) do
      :ok ->
        IO.puts("rotation complete: user_id=#{user_id}")
        warn_failed_attachments(user_id)
        :ok

      {:error, :verify_pending} ->
        IO.puts(
          :stderr,
          "WAIT: attachment verifies are pending for this user; retry in a minute " <>
            "(after 10 minutes their direct uploads drain to the server route)"
        )

        exit({:shutdown, 6})

      # `writes_running`: a save was under way each time it tried to start.
      {:error, busy}
      when busy in [:rotation_in_progress, :rotation_taken_over, :writes_running] ->
        IO.puts(
          :stderr,
          "WAIT: busy (#{busy}): another run of this rotation is live or stopped under 10 " <>
            "minutes ago, or the user is saving; run again later (section T3.7.4 of the " <>
            "encryption operations runbook)"
        )

        exit({:shutdown, 2})

      {:error, :not_found} ->
        IO.puts(:stderr, "ERROR: user not found user_id=#{user_id}")
        exit({:shutdown, 3})

      {:error, {:user_vanished_mid_rotation, _}} ->
        IO.puts(
          :stderr,
          "FATAL: user deleted during rotation; data state may be inconsistent — investigate before retry"
        )

        exit({:shutdown, 4})

      {:error, :half_state_pending} ->
        IO.puts(
          :stderr,
          "FATAL: a rotation by an older release was cut off and its new key was not saved; " <>
            "rows it converted are under a lost key. Do not clear the lock or retry: restore " <>
            "the database snapshot (Half-state recovery in the encryption operations runbook)"
        )

        exit({:shutdown, 5})

      {:error, :rotation_disabled} ->
        IO.puts(
          :stderr,
          "ERROR: refused, nothing changed: DEK rotation is off because it does not convert " <>
            "everything yet (#3198). Before setting DEK_ROTATION_ENABLED, read section T3.7.4 of the " <>
            "encryption operations runbook"
        )

        exit({:shutdown, 8})

      {:error, :drift_copies_held} ->
        IO.puts(
          :stderr,
          "ERROR: refused, nothing changed: the user has note_revisions rows with origin 'drift', " <>
            "which a rotation would make unreadable (#1713); rewrap or restore them first"
        )

        exit({:shutdown, 7})

      {:error, reason} ->
        IO.puts(
          :stderr,
          "ERROR: rotation FAILED — investigate before retry reason=#{inspect(reason)}"
        )

        exit({:shutdown, 1})
    end
  end

  # Spec 2026-12-09 M-3: rows that failed verify before this rotation hold a
  # hash under the old key; only a user re-upload replaces them.
  defp warn_failed_attachments(user_id) do
    import Ecto.Query

    count =
      Engram.Repo.with_tenant!(user_id, fn ->
        Engram.Repo.one(
          from(a in Engram.Attachments.Attachment,
            where: a.user_id == ^user_id and a.verified == false and is_nil(a.deleted_at),
            select: count(a.id)
          )
        )
      end)

    if count > 0 do
      IO.puts(
        :stderr,
        "WARNING: #{count} attachment(s) failed verify before this rotation and need a " <>
          "re-upload by the user; they cannot be re-verified under the new key"
      )
    end
  end
end
