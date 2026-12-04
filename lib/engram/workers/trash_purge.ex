defmodule Engram.Workers.TrashPurge do
  @moduledoc """
  Hourly purge of notes trashed more than 30 days ago: each is STRIPPED
  (`Engram.Notes.HardDelete.strip_trashed/2`), its content, children, index
  points and version blobs gone, its `notes` row kept as a tombstone.
  Attachments are never touched (shared, with their own trash and GC).

  Why a tombstone and not a row delete: the catch-up feed
  (`Notes.list_changes_by_seq/4`) serves deletes as rows past a device's
  cursor, and the plugin applies them by path. A device offline since
  before the delete must still find the row, path and all.

  `seq` is not bumped. A cursor below the tombstone's seq is served the
  tombstone at that seq (now with no content); a cursor at or past it has
  already applied the delete, and the strip changes nothing a delete reads.
  A bump would re-send the delete to every device and buys nothing.

  Dark: does nothing (no query past the flag read) unless the flags-only
  `trash_purge` key is `true`.

  Paced: each run reads at most `@scan` candidates, then strips at most
  `@per_tenant` notes per owner and `@batch` in all; the next run takes the
  next ones. A tenant's window is the longer of 30 days and its plan's
  restore window (`Billing.trash_retention_days/1`), so nothing still
  restorable is stripped.

  Only notes a user trashed (`HardDelete.user_trashed/1`): rename
  tombstones are kept. Discovery reads `notes_trashed_deleted_at`, oldest
  first.

  Tenancy: discovery is cross-tenant, on `Repo.maintenance()` (refused where
  RLS is enforced with no maintenance pool, `Repo.maintenance_only/3`); every
  strip runs in its owner's `with_tenant`.

  Idempotent and restore-safe: a note restored, re-pushed or already gone by
  the time its turn comes is kept (`deleted_at` re-checked under the row
  lock). A failed index delete leaves the note for the next run.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Logger.Metadata
  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.ServiceConfig

  require Logger

  @min_days 30
  @scan 500
  @per_tenant 10
  @batch 50

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if ServiceConfig.get(:trash_purge, false) == true,
      do: run(@batch, @per_tenant),
      else: :ok
  end

  @doc false
  def run(batch, per_tenant) do
    Repo.maintenance_only(
      "trash_purge",
      "RLS is enforced and no maintenance pool is configured, so discovery would read zero rows",
      fn -> purge(batch, per_tenant) end
    )
  end

  defp purge(batch, per_tenant) do
    now = DateTime.utc_now()

    counts =
      candidates(DateTime.add(now, -@min_days, :day))
      |> Enum.group_by(& &1.user_id)
      |> Enum.flat_map(fn {user_id, notes} ->
        cutoff = cutoff(user_id, now)

        # A restore window longer than the scan's 30 days: its younger notes
        # are not due, so they take no slot and get no index delete.
        notes
        |> Enum.filter(&(DateTime.compare(&1.deleted_at, cutoff) == :lt))
        |> Enum.take(per_tenant)
        |> Enum.map(&{&1, cutoff})
      end)
      # group_by orders owners by id: re-sort so the batch is the oldest.
      |> Enum.sort_by(fn {note, _cutoff} -> note.deleted_at end, DateTime)
      |> Enum.take(batch)
      |> Enum.map(fn {note, cutoff} -> purge_one(note, cutoff) end)
      |> Enum.frequencies()

    Logger.info(
      "trash_purge stripped=#{counts[:stripped] || 0} kept=#{counts[:kept] || 0} " <>
        "failed=#{counts[:failed] || 0}",
      Metadata.with_category(:info, :oban, [])
    )

    :ok
  end

  # Oldest first on `notes_trashed_deleted_at`. ponytail: one tenant with
  # more than @scan old notes fills the scan, so a run purges only its
  # @per_tenant and no one else's until it drains (a 10k-note bulk delete
  # is ~1000 runs); partition by owner if that bites.
  defp candidates(cutoff) do
    Repo.cross_tenant(fn ->
      Repo.maintenance().all(
        from(n in HardDelete.user_trashed(cutoff),
          select: %{id: n.id, user_id: n.user_id, vault_id: n.vault_id, deleted_at: n.deleted_at},
          order_by: n.deleted_at,
          limit: @scan
        )
      )
    end)
  end

  defp cutoff(user_id, now) do
    days =
      case Repo.get(User, user_id) do
        %User{} = user -> max(@min_days, Billing.trash_retention_days(user))
        nil -> @min_days
      end

    DateTime.add(now, -days, :day)
  end

  defp purge_one(note, cutoff) do
    case HardDelete.strip_trashed(note, cutoff) do
      {:error, reason} ->
        Logger.warning(
          "trash_purge index delete failed, retried next run",
          Metadata.with_category(:warning, :oban,
            note_id: note.id,
            reason: Metadata.safe_reason(reason)
          )
        )

        :failed

      result ->
        result
    end
  end
end
