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

  Paced: each run strips at most `@per_tenant` notes per owner and `@batch`
  in all, oldest first; the next run takes the next ones. A tenant's window
  is the longer of 30 days and its plan's restore window
  (`Billing.trash_retention_days/1`), so nothing still restorable is
  stripped.

  Only notes a user trashed (`HardDelete.user_trashed/1`): rename
  tombstones are kept. Discovery reads `notes_trashed_deleted_at` in
  keyset pages of `@page`, oldest first, at most `@pages` pages a run
  (SQL phase 2 T1c, fair discovery). An owner whose share is full, or whose
  next note is still inside its window (so all its later ones are too),
  is left out of the following pages: one owner with thousands of old
  notes cannot fill every page and starve the rest.

  Per-note isolation (T1c): a strip that raises hands its note to its own
  `Engram.Workers.TrashPurgeNote` job and the batch goes on. Discovery skips
  a note that has such a job, live or discarded, so one bad note no longer
  leads every run. Failures count `[:engram, :trash_purge, :failed]`
  (`reason`: `"raised"`, `"index_delete"`, `"discarded"`).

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
  alias Engram.Jobs
  alias Engram.Logger.Metadata
  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.TrashPurgeNote

  require Logger

  @min_days 30
  @page 500
  @pages 3
  @per_tenant 10
  @batch 50

  @failed_event [:engram, :trash_purge, :failed]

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
      DateTime.add(now, -@min_days, :day)
      |> discover(now, batch, per_tenant)
      |> Enum.map(fn {note, cutoff} -> purge_one(note, cutoff) end)
      |> Enum.frequencies()

    Logger.info(
      "trash_purge stripped=#{counts[:stripped] || 0} kept=#{counts[:kept] || 0} " <>
        "failed=#{counts[:failed] || 0} handed_off=#{counts[:handed_off] || 0}",
      Metadata.with_category(:info, :oban, [])
    )

    :ok
  end

  # The run's notes, oldest first, as `{note, owner_cutoff}`: at most
  # `per_tenant` per owner and `batch` in all, from at most `@pages` keyset
  # pages. `out` holds the owners left out of later pages (share full, or
  # the rest of their trash not yet due).
  defp discover(scan_cutoff, now, batch, per_tenant) do
    state = %{taken: [], n: 0, per_owner: %{}, cutoffs: %{}, out: MapSet.new(), at: nil, ties: []}
    discover(state, scan_cutoff, now, {batch, per_tenant}, @pages)
  end

  defp discover(state, scan_cutoff, now, {batch, _} = caps, pages_left) do
    rows = page(scan_cutoff, state)

    free =
      rows |> Enum.map(& &1.id) |> then(&Jobs.reject_held(TrashPurgeNote, &1)) |> MapSet.new()

    state = rows |> Enum.reduce(state, &consider(&1, &2, free, now, caps)) |> after_page(rows)

    if length(rows) == @page and state.n < batch and pages_left > 1,
      do: discover(state, scan_cutoff, now, caps, pages_left - 1),
      else: Enum.reverse(state.taken)
  end

  defp consider(row, state, free, now, {batch, per_tenant}) do
    if state.n >= batch or MapSet.member?(state.out, row.user_id),
      do: state,
      else: consider_owner(row, state, free, now, per_tenant)
  end

  defp consider_owner(row, state, free, now, per_tenant) do
    owner = row.user_id
    {cutoff, state} = owner_cutoff(state, owner, now)
    count = Map.get(state.per_owner, owner, 0)

    cond do
      # Pages are oldest first, so an owner's later notes are younger still:
      # a longer restore window leaves them all out of this run.
      DateTime.compare(row.deleted_at, cutoff) != :lt or count >= per_tenant ->
        %{state | out: MapSet.put(state.out, owner)}

      # Its own TrashPurgeNote job owns it.
      not MapSet.member?(free, row.id) ->
        state

      true ->
        out = if count + 1 >= per_tenant, do: MapSet.put(state.out, owner), else: state.out

        %{
          state
          | taken: [{row, cutoff} | state.taken],
            n: state.n + 1,
            per_owner: Map.put(state.per_owner, owner, count + 1),
            out: out
        }
    end
  end

  # The keyset: the next page starts at the last row's `deleted_at`, minus
  # the ids already read at exactly that instant. A bulk delete stamps one
  # `deleted_at` on every note it trashes, so ties are common, and the index
  # is on `deleted_at` alone (no tiebreak column to order by).
  defp after_page(state, []), do: state

  defp after_page(state, rows) do
    at = List.last(rows).deleted_at
    tied = for r <- rows, r.deleted_at == at, do: r.id
    %{state | at: at, ties: if(state.at == at, do: state.ties ++ tied, else: tied)}
  end

  defp owner_cutoff(state, owner, now) do
    case state.cutoffs do
      %{^owner => cutoff} ->
        {cutoff, state}

      cutoffs ->
        cutoff = cutoff(owner, now)
        {cutoff, %{state | cutoffs: Map.put(cutoffs, owner, cutoff)}}
    end
  end

  # Oldest first on `notes_trashed_deleted_at`, from the keyset, leaving out
  # the owners already served or not yet due.
  defp page(scan_cutoff, state) do
    query =
      from(n in HardDelete.user_trashed(scan_cutoff),
        select: %{id: n.id, user_id: n.user_id, vault_id: n.vault_id, deleted_at: n.deleted_at},
        order_by: n.deleted_at,
        limit: @page
      )
      |> after_key(state.at, state.ties)
      |> without_owners(MapSet.to_list(state.out))

    Repo.cross_tenant(fn -> Repo.maintenance().all(query) end)
  end

  defp after_key(query, nil, _ties), do: query

  defp after_key(query, at, ties),
    do: where(query, [n], n.deleted_at >= ^at and n.id not in type(^ties, {:array, Ecto.UUID}))

  defp without_owners(query, []), do: query

  defp without_owners(query, owners),
    do: where(query, [n], n.user_id not in type(^owners, {:array, Ecto.UUID}))

  @doc """
  The strip cutoff for `user_id`'s trash at `now`: the longer of 30 days and
  the owner's plan restore window. Shared with `TrashPurgeNote`.
  """
  @spec cutoff(Ecto.UUID.t(), DateTime.t()) :: DateTime.t()
  def cutoff(user_id, now) do
    days =
      case Repo.get(User, user_id) do
        %User{} = user -> max(@min_days, Billing.trash_retention_days(user))
        nil -> @min_days
      end

    DateTime.add(now, -days, :day)
  end

  @doc """
  Counts one purge failure (`trash_purge_failed_total{reason}`): `"raised"`
  (handed to a `TrashPurgeNote` job), `"index_delete"` (retried next run) or
  `"discarded"` (a `TrashPurgeNote` job's last attempt failed).
  """
  @spec count_failed(String.t()) :: :ok
  def count_failed(reason), do: :telemetry.execute(@failed_event, %{count: 1}, %{reason: reason})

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

        count_failed("index_delete")
        :failed

      result ->
        result
    end
  rescue
    e -> hand_off(note, e)
  catch
    :exit, reason -> hand_off(note, reason)
  end

  # The strip raised (its transaction rolled back): the note goes to its own
  # job, and the batch goes on with the next.
  defp hand_off(note, reason) do
    count_failed("raised")

    meta = [note_id: note.id, reason: Metadata.safe_reason(reason)]

    case Oban.insert(TrashPurgeNote.job(note)) do
      {:ok, _job} ->
        Logger.warning(
          "trash_purge strip raised, handed to its own job",
          Metadata.with_category(:warning, :oban, meta)
        )

        :handed_off

      {:error, _error} ->
        Logger.error(
          "trash_purge strip raised and the hand-off failed, retried next run",
          Metadata.with_category(:error, :oban, meta)
        )

        :failed
    end
  end
end
