defmodule Engram.Workers.AccountExport do
  @moduledoc """
  Builds an account export: one zip per vault (`Engram.Accounts.Export.Streamer`),
  then the "ready" email (`Engram.Workers.AccountExportEmail`).

  The row is the job's memory. A deploy, a crash or a timeout leaves it
  `:running` with the finished archives in `s3_keys` and the open upload in
  `s3_upload_ids`; the next attempt drops that upload and goes on with the
  first vault that has no archive. A vault cut half way starts over, a zip
  stream cannot be picked up in the middle.

  A failed attempt keeps the row `:running` for the next one. Only the last one
  marks it `:failed`, which costs the user no quota, and deletes what it wrote.
  An attempt that is killed outright cannot do that:
  `Engram.Workers.ExportExpirySweep` fails a row whose job is no longer queued.

  There is one export slot per node, so an attempt stops by itself shortly
  before its timeout (`:out_of_time`). If it finished a vault, the next one
  goes on from there, after whoever else is waiting. If not, no later attempt
  will either: the export fails as too large instead of holding the slot again.

  An account deleted meanwhile (`deleted_at` is set before anything is wiped)
  stops the job at its next part, or at the end, and everything it stored goes.
  """

  use Oban.Worker,
    queue: :export,
    # A deploy that cuts a running export spends an attempt.
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.Export
  alias Engram.Accounts.Export.Contents
  alias Engram.Accounts.Export.InterruptedError
  alias Engram.Accounts.Export.Schema
  alias Engram.Accounts.Export.Store
  alias Engram.Accounts.Export.Streamer
  alias Engram.Accounts.User
  alias Engram.Crypto.RotationGate
  alias Engram.Jobs
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.ServiceConfig.Flags
  alias Engram.Workers.AccountExportEmail

  require Logger

  @flags_wait_s 15
  @rotation_wait_s 60
  # Lets the exports of others that are waiting go first.
  @next_vaults_wait_s 60

  # Kept free at the end of an attempt: the last part and its retries, closing
  # the upload, and the cleanup when it stops.
  @stop_before_timeout_ms :timer.minutes(5)

  # The row's `error_reason` while the first vault still to do needs the large
  # zip layout. Cleared with that vault.
  @needs_zip64 "needs_zip64"

  # `Jobs.longest_timeout/0` (55 min), just under the Lifeline `rescue_after`. This walks every row it
  # owns, and none of the long queues (crypto_backfill/export/cleanup) is
  # user-facing — a slot held here costs nothing, while a kill mid-rotation
  # costs a lot. Finite is the point, not tight. See #1496.
  @impl Oban.Worker
  def timeout(_job), do: Jobs.longest_timeout()

  # 5, 10, 20 and 40 minutes: a storage or key-service outage of up to an hour
  # must not use up every attempt. The export stays "running" for the user
  # meanwhile, and a waiting job is not "abandoned" to `ExportExpirySweep`.
  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Jobs.capped_backoff(300, attempt - 1, 3_600, 0.1)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"export_id" => id} = args} = job) do
    # At boot jobs run before the flags load, and "off" fails the export.
    if Flags.settled?() do
      case owner(args) do
        # Row gone (user hard-deleted mid-export). Nothing to do.
        nil -> :ok
        {:error, _} = error -> error
        user_id -> run(id, user_id, job)
      end
    else
      {:snooze, @flags_wait_s}
    end
  end

  defp run(id, user_id, job) do
    case fetch(id, user_id) do
      nil ->
        # Deleted with its account. A killed attempt may have finished an
        # archive after the account's files were wiped.
        Store.delete_all(user_id, id)

      # Finished by an attempt that was killed before Oban heard of it. Failed
      # is final too: the user may have made a newer one since.
      %Schema{status: status} when status in [:ready, :expired, :failed] ->
        :ok

      %Schema{} = export ->
        attempt(export, job)
    end
  end

  defp attempt(export, job) do
    last? = job.attempt >= job.max_attempts

    with :ok <- readable(export.user_id),
         {:ok, running} <- start(export) do
      {:ok, archives, bytes} =
        Streamer.run(running,
          save: &save_progress(running, &1),
          check: fn -> check(running) end,
          last?: last?,
          deadline: System.monotonic_time(:millisecond) + time_limit_ms(),
          zip64: running.error_reason == @needs_zip64
        )

      finish(running, archives, bytes)
    else
      # A newer export is active (`account_exports_one_active_per_user`), and a
      # retry of this one would hit it again: let the newer one win.
      {:error, %Ecto.Changeset{errors: errors}} ->
        with :ok <- fail(export, inspect(errors)), do: {:cancel, :superseded}

      {:error, reason} ->
        retry(export, reason, last?)
    end
  rescue
    e in InterruptedError ->
      case e.reason do
        :gone ->
          # A user marked deleted still has the row, until the delete finishes.
          # Whatever `fail` could not delete, `delete_all` tries again and reports.
          _ = fail(export, "account deleted")
          Store.delete_all(export.user_id, export.id)

        :disabled ->
          with :ok <- fail(export, "disabled"), do: {:cancel, :disabled}

        :rotation_in_progress ->
          {:snooze, @rotation_wait_s}

        :out_of_time ->
          out_of_time(export)

        :needs_zip64 ->
          _ = update_active(export, error_reason: @needs_zip64, updated_at: DateTime.utc_now())
          {:snooze, 1}

        reason ->
          retry(export, reason, job.attempt >= job.max_attempts)
      end

    e ->
      Logger.error(
        "account export attempt raised",
        Metadata.with_category(:error, :data,
          user_id: export.user_id,
          reason: Metadata.safe_reason(e)
        )
      )

      retry(export, e, job.attempt >= job.max_attempts)
  end

  defp time_limit_ms do
    Application.get_env(
      :engram,
      :account_export_time_limit_ms,
      Jobs.longest_timeout() - @stop_before_timeout_ms
    )
  end

  # `export` is the row as this attempt found it. `Export.failure/1` turns the
  # reason into what Settings says.
  defp out_of_time(export) do
    case fetch(export.id, export.user_id) do
      %Schema{s3_keys: keys} when length(keys) > length(export.s3_keys) ->
        {:snooze, @next_vaults_wait_s}

      _ ->
        with :ok <- fail(export, "too_large"), do: {:cancel, :too_large}
    end
  end

  defp retry(export, reason, last?) do
    reason = Metadata.safe_reason(reason)
    _ = if last?, do: fail(export, reason)
    {:error, reason}
  end

  # An account whose key cannot be opened would get a zip of nothing but
  # warnings. One that never had a key holds nothing encrypted.
  defp readable(user_id) do
    with %User{deleted_at: nil} = user <- Accounts.get_user_uncached(user_id),
         :ok <- RotationGate.check_user(user),
         nil <- Contents.key_fault(user) do
      check_enabled()
    else
      {:key, _label} = fault -> {:error, fault}
      {:error, :rotation_in_progress} -> raise InterruptedError, reason: :rotation_in_progress
      _ -> raise InterruptedError, reason: :gone
    end
  end

  defp check_enabled,
    do: if(Export.enabled?(), do: :ok, else: raise(InterruptedError, reason: :disabled))

  # Before each part (at least 8 MiB): one indexed read, so a deleted account or
  # the kill switch stops a long export within seconds.
  defp check(export) do
    _ = check_enabled()

    live? = Repo.with_tenant!(export.user_id, fn -> Repo.exists?(active(export)) end)
    if live?, do: :ok, else: raise(InterruptedError, reason: :gone)
  end

  # This export while it may still be written for: running, its owner not
  # deleted. Every write below goes through it, so none lands on a row that was
  # failed, or an account that was deleted, in the meantime.
  defp active(export) do
    from(e in Schema,
      join: u in User,
      on: u.id == e.user_id,
      where: e.id == ^export.id and e.status == :running and is_nil(u.deleted_at)
    )
  end

  # `user_id` was not always in the args (#1758). The owner is what
  # this read discovers, so no tenant can scope it; hence the maintenance pool.
  # ponytail: legacy bridge, delete once no pre-#1758 export job can be in flight.
  #
  # Refuses where RLS is enforced and no maintenance pool exists: there the read
  # returns nil, which is indistinguishable from "row gone", and the export
  # would sit :pending forever behind `account_exports_one_active_per_user`.
  defp owner(%{"user_id" => user_id}), do: user_id

  defp owner(%{"export_id" => id}) do
    if Repo.tenancy_unsafe?() do
      {:error, :tenancy_unsafe}
    else
      Repo.cross_tenant(fn ->
        Repo.maintenance().one(from(e in Schema, where: e.id == ^id, select: e.user_id))
      end)
    end
  end

  defp fetch(id, user_id), do: Repo.with_tenant!(user_id, fn -> Repo.get(Schema, id) end)

  # `mode: :savepoint`: an Oban retry of a :failed export, after the user has
  # requested a new one, trips `account_exports_one_active_per_user` on the
  # flip to :running. Without a savepoint `with_tenant/2`'s role reset dies
  # with 25P02 and the job crashes instead of failing the export.
  defp start(export) do
    # What cannot be dropped now stays on the row, through every save below:
    # nothing else remembers it. The sweep tries again.
    stale = Store.purge(export.s3_upload_ids || [], export.s3_keys || [])
    Enum.each(stale, fn {_, why} -> warn("could not drop a stale upload", export, why) end)

    changeset =
      Schema.changeset(export, %{status: :running, s3_upload_ids: Enum.map(stale, &elem(&1, 0))})

    Repo.with_tenant!(export.user_id, fn -> Repo.update(changeset, mode: :savepoint) end)
  end

  # `export` is what `start/1` returned: its uploads are the stale ones.
  defp save_progress(export, %{s3_keys: keys, s3_upload_ids: open}) do
    set = [
      updated_at: DateTime.utc_now(),
      s3_keys: keys,
      s3_upload_ids: export.s3_upload_ids ++ open,
      error_reason: if(keys == export.s3_keys, do: export.error_reason)
    ]

    if update_active(export, set) == 0, do: raise(InterruptedError, reason: :gone)
    :ok
  end

  defp update_active(export, set) do
    {n, _} =
      Repo.with_tenant!(export.user_id, fn -> Repo.update_all(active(export), set: set) end)

    n
  end

  # The email is queued with the flip to :ready or not at all.
  defp finish(export, archives, bytes) do
    now = DateTime.utc_now()

    set = [
      status: :ready,
      s3_keys: archives,
      s3_upload_ids: export.s3_upload_ids,
      size_bytes: bytes,
      error_reason: nil,
      ready_at: now,
      expires_at: DateTime.add(now, Export.ready_ttl_seconds(), :second),
      updated_at: now
    ]

    Repo.with_tenant!(export.user_id, fn ->
      case Repo.update_all(active(export), set: set) do
        {1, _} ->
          _ = if archives != [], do: AccountExportEmail.enqueue!(export)
          :ok

        {0, _} ->
          :gone
      end
    end)
    |> case do
      :ok -> :ok
      :gone -> raise InterruptedError, reason: :gone
    end
  end

  defp fail(export, reason) do
    export = fetch(export.id, export.user_id)
    if export, do: Export.fail(export, reason), else: :ok
  end

  defp warn(message, export, reason) do
    Logger.warning(
      "account export: #{message}",
      Metadata.with_category(:warning, :data,
        user_id: export.user_id,
        reason: Metadata.safe_reason(reason)
      )
    )
  end
end
