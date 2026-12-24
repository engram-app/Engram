defmodule Engram.Workers.ExportExpirySweep do
  @moduledoc """
  Hourly sweep of account exports (#859): deletes every archive that is past its
  download window, and what a failed export left behind.

  An export archive is a complete copy of a user's personal data; the
  download window is 3 days (`expires_at` stamped by AccountExport). Rows
  past the window flip `:expired` FIRST — `mint_download_url` gates on
  `:ready`, so a half-deleted archive is never offered for download — then
  their stored archives are deleted and cleared from `s3_keys`.

  It also fails an export whose job is no longer queued (every attempt was
  killed): left `:running` it would block the user's next request for good.

  Failure semantics:

    * An upload an earlier attempt of a finished export could not drop is
      dropped here too, before its zips expire and without touching them.
    * A failed or malformed key entry is RETAINED on the (now `:expired`)
      row with a per-key warning, and the next run retries it — the sweep
      also picks up `:expired` and `:failed` rows that still name an archive
      or an open upload. Rows are never cleared while a blob might survive
      (that would orphan personal data in S3 with no record left to reap it).
    * A raise while sweeping one export is caught + logged and the loop
      continues — one bad export never blocks every other user's cleanup.
    * Expired archives go first: a failure to look for abandoned exports fails
      the run (Oban retries it) after they are gone.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  import Ecto.Query

  alias Engram.Accounts.Export
  alias Engram.Accounts.Export.Schema
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Workers.AccountExport

  require Logger

  # A row is only judged abandoned once nothing has touched it for this long:
  # its job may be between two states.
  @abandoned_after_s 15 * 60

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(_job) do
    # Filtered by the tenant policy, the read below returns [] and the sweep
    # reports success while archives of personal data stay in S3 forever.
    Repo.maintenance_only(
      "export_expiry_sweep",
      "RLS is enforced and no maintenance pool is " <>
        "configured, so the expired-export read would return zero rows",
      fn -> sweep() end
    )
  end

  # Same gate as `OrphanSweep`: the fallback `Repo` is only correct where RLS
  # is not enforced.

  # Every query runs on `Repo.maintenance()`: this sweep spans tenants by
  # definition. `cross_tenant/1` is a no-op on the maintenance pool and silences
  # the app tripwire on the `Repo` fallback, which the gate above allows only
  # where RLS is not enforced.
  defp sweep do
    repo = Repo.maintenance()
    :ok = sweep_due(repo)
    # What such an export wrote goes in the same run.
    if fail_abandoned(repo) > 0, do: sweep_due(repo), else: :ok
  end

  defp sweep_due(repo) do
    now = DateTime.utc_now()

    due =
      Repo.cross_tenant(fn ->
        repo.all(
          from(e in Schema,
            where:
              (e.status == :ready and e.expires_at <= ^now) or
                (e.status in [:ready, :expired, :failed] and
                   fragment("coalesce(array_length(?, 1), 0) > 0", e.s3_upload_ids)) or
                (e.status in [:expired, :failed] and
                   fragment("coalesce(array_length(?, 1), 0) > 0", e.s3_keys))
          )
        )
      end)

    Enum.each(due, fn export ->
      try do
        sweep_export(repo, export, now)
      rescue
        error ->
          Logger.error(
            "export_expiry_sweep: sweep raised, continuing with remaining exports",
            Metadata.with_category(:error, :data,
              user_id: export.user_id,
              reason: Metadata.safe_reason(error)
            )
          )
      end
    end)

    :ok
  end

  defp sweep_export(repo, %Schema{} = export, now) do
    save = &({:ok, _} = save(&1, repo))

    cond do
      export.status != :ready ->
        export |> Export.purge(save) |> warn_kept(export)

      export.expires_at && DateTime.compare(export.expires_at, now) != :gt ->
        # Expire BEFORE deleting: from this point the archive is not
        # downloadable regardless of how far the blob deletes get.
        {:ok, expired} = export |> Schema.changeset(%{status: :expired}) |> save(repo)
        expired |> Export.purge(save) |> warn_kept(export)

      true ->
        export |> Export.purge_uploads(save) |> warn_kept(export)
    end
  end

  defp warn_kept(failed, export) do
    for {entry, reason} <- failed do
      Logger.warning(
        "export_expiry_sweep: blob delete failed, key retained for next run",
        Metadata.with_category(:warning, :data,
          user_id: export.user_id,
          reason: Metadata.safe_reason(reason),
          key_present: is_binary(entry["key"])
        )
      )
    end

    :ok
  end

  # How many it failed. The queue is part of the lookup: without it Postgres
  # reads every pending job of every worker (`Engram.Jobs.unique/2`).
  defp fail_abandoned(repo) do
    before = DateTime.add(DateTime.utc_now(), -@abandoned_after_s, :second)
    states = Enum.map(Oban.Job.states() -- [:completed, :discarded, :cancelled], &to_string/1)

    queued =
      from(j in Oban.Job,
        where: j.queue == "export" and j.worker == ^inspect(AccountExport) and j.state in ^states,
        where: fragment("?->>'export_id'", j.args) == fragment("?::text", parent_as(:export).id)
      )

    abandoned =
      from(e in Schema,
        as: :export,
        where: e.status in [:pending, :running] and e.updated_at < ^before,
        where: not exists(queued)
      )

    {n, _} =
      Repo.cross_tenant(fn ->
        repo.update_all(abandoned,
          set: [status: :failed, error_reason: "abandoned", updated_at: DateTime.utc_now()]
        )
      end)

    if n > 0 do
      Logger.warning(
        "export_expiry_sweep: failed exports whose job is gone",
        Metadata.with_category(:warning, :data, count: n)
      )
    end

    n
  end

  defp save(changeset, repo), do: Repo.cross_tenant(fn -> repo.update(changeset) end)
end
