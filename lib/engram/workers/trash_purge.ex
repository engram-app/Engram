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

  Only notes a user trashed (`HardDelete.user_trashed/0`): rename
  tombstones are kept. Discovery is per owner, on
  `notes_trashed_user_deleted_at` (Engram#2996), so the rows a run reads do
  not grow with any owner's backlog:

    1. Walk up to `@owners` owners in `user_id` order from a persisted
       cursor (`Engram.Maintenance.Cursor`), one index descent each: an
       owner's first entry is its oldest trash. One row per owner.
    2. Load those owners' windows in a fixed number of queries
       (`cutoffs/2`), and keep the owners whose oldest note is due.
    3. Serve the `batch` owners with the oldest due note: read each one's
       due notes from its own index range, at most `per_tenant` plus
       `@held_slack` rows (room for notes held by a `TrashPurgeNote` job).

  So a run reads at most `@owners + 1` walk rows plus `batch * (per_tenant
  + @held_slack)` note rows. An owner on a 365-day window with 200k
  not-yet-due notes costs one walk row. The next run resumes at the first
  owner left waiting, else after the walk; a walk that reached the end
  starts over.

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
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.TrashPurgeNote

  require Logger

  @min_days 30
  @owners 1_000
  @held_slack 10
  @per_tenant 10
  @batch 50
  @cursor "trash_purge"
  @first_uuid "00000000-0000-0000-0000-000000000000"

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
  def run(batch, per_tenant, owners \\ @owners) do
    Repo.maintenance_only(
      "trash_purge",
      "RLS is enforced and no maintenance pool is configured, so discovery would read zero rows",
      fn -> purge({batch, per_tenant, owners}) end
    )
  end

  defp purge(caps) do
    now = DateTime.utc_now()

    counts =
      DateTime.add(now, -@min_days, :day)
      |> discover(now, caps)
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
  # `per_tenant` per owner and `batch` in all (see the moduledoc's steps).
  defp discover(scan_cutoff, now, {batch, per_tenant, owners}) do
    start = with %{"user_id" => id} <- Cursor.get(@cursor), do: id
    {window, next} = walk(start, owners)

    due = for {owner, oldest} <- window, DateTime.before?(oldest, scan_cutoff), do: owner
    cutoffs = cutoffs(due, now)

    {served, waiting} =
      window
      |> Enum.filter(fn {owner, oldest} ->
        Map.has_key?(cutoffs, owner) and DateTime.before?(oldest, cutoffs[owner])
      end)
      |> Enum.sort_by(&elem(&1, 1), DateTime)
      |> Enum.split(batch)

    {taken, cut} = take(served, cutoffs, batch, per_tenant)
    resume(window, Enum.map(waiting, &elem(&1, 0)) ++ cut, next)
    taken
  end

  # Up to `owners` owners with trash, in `user_id` order from `start`
  # (inclusive), each with its oldest trashed note's `deleted_at`, plus the
  # owner after them (where the next run starts), or nil at the end. A loose
  # index scan: each step is one descent of `notes_trashed_user_deleted_at`
  # past the previous owner, whatever that owner's backlog.
  defp walk(start, owners) do
    first =
      from(n in HardDelete.user_trashed(),
        where: n.user_id >= type(^(start || @first_uuid), Ecto.UUID),
        order_by: [n.user_id, n.deleted_at],
        limit: 1,
        select: %{user_id: n.user_id, deleted_at: n.deleted_at}
      )

    after_owner =
      from(n in HardDelete.user_trashed(),
        where: n.user_id > parent_as(:owner).user_id,
        order_by: [n.user_id, n.deleted_at],
        limit: 1,
        select: %{user_id: n.user_id, deleted_at: n.deleted_at}
      )

    step =
      from(o in "trash_purge_owners",
        as: :owner,
        inner_lateral_join: nx in subquery(after_owner),
        on: true,
        where: o.walked <= ^owners,
        select: %{user_id: nx.user_id, deleted_at: nx.deleted_at, walked: o.walked + 1}
      )

    seed =
      from(f in subquery(first),
        select: %{user_id: f.user_id, deleted_at: f.deleted_at, walked: 1}
      )

    rows =
      from(o in "trash_purge_owners",
        select: {type(o.user_id, Ecto.UUID), type(o.deleted_at, :utc_datetime_usec)}
      )
      |> recursive_ctes(true)
      |> with_cte("trash_purge_owners", as: ^union_all(seed, ^step))
      |> read()
      # Walk order is `user_id` order (lowercase uuid text sorts as the
      # bytes do); sorted here, not by an ORDER BY over the CTE.
      |> Enum.sort_by(&elem(&1, 0))

    case Enum.split(rows, owners) do
      {window, [{next, _} | _]} -> {window, next}
      {window, []} -> {window, nil}
    end
  end

  # The next run starts at the first owner left waiting (its due notes were
  # not reached this run: not served, or served but cut by the batch cap),
  # else at the owner after the walk; a walk that reached the end starts
  # over.
  defp resume(window, waiting, next) do
    left = MapSet.new(waiting)

    case Enum.find(window, &MapSet.member?(left, elem(&1, 0))) || {next, nil} do
      {nil, _} -> Cursor.reset(@cursor)
      {owner, _} -> Cursor.put(@cursor, %{"user_id" => owner})
    end
  end

  # Each served owner's due notes from its own index range, oldest first,
  # less those a `TrashPurgeNote` job holds: `per_tenant` an owner and
  # `batch` in all, oldest first across owners. Also returns the owners with
  # a free due note the `batch` cap cut, so `resume/3` keeps them waiting.
  defp take([], _cutoffs, _batch, _per_tenant), do: {[], []}

  defp take(served, cutoffs, batch, per_tenant) do
    owners = Enum.map(served, &elem(&1, 0))
    ats = Enum.map(owners, &Map.fetch!(cutoffs, &1))

    # The cutoff as a row compare on `(user_id, deleted_at)`: with the owner
    # pinned it means `deleted_at < cutoff`, but only
    # `notes_trashed_user_deleted_at` takes it as an index condition, so
    # `notes_trashed_deleted_at` could serve this only as an ordered walk
    # filtering on both, through every other owner's older trash.
    due =
      from(n in HardDelete.user_trashed(),
        where:
          n.user_id == parent_as(:owner).user_id and
            fragment(
              "(?, ?) < (?, ?)",
              n.user_id,
              n.deleted_at,
              parent_as(:owner).user_id,
              parent_as(:owner).cutoff
            ),
        order_by: n.deleted_at,
        limit: ^(per_tenant + @held_slack),
        select: %{id: n.id, user_id: n.user_id, vault_id: n.vault_id, deleted_at: n.deleted_at}
      )

    rows =
      from(
        o in fragment(
          "SELECT * FROM unnest(?::uuid[], ?::timestamptz[]) AS o(user_id, cutoff)",
          type(^owners, {:array, Ecto.UUID}),
          type(^ats, {:array, :utc_datetime_usec})
        ),
        as: :owner,
        inner_lateral_join: n in subquery(due),
        on: true,
        select: n
      )
      |> read()

    free =
      rows |> Enum.map(& &1.id) |> then(&Jobs.reject_held(TrashPurgeNote, &1)) |> MapSet.new()

    rows
    |> Enum.filter(&MapSet.member?(free, &1.id))
    |> Enum.group_by(& &1.user_id)
    |> Enum.flat_map(fn {owner, notes} ->
      notes
      |> Enum.sort_by(& &1.deleted_at, DateTime)
      |> Enum.take(per_tenant)
      |> Enum.map(&{&1, Map.fetch!(cutoffs, owner)})
    end)
    |> Enum.sort_by(&elem(&1, 0).deleted_at, DateTime)
    |> Enum.split(batch)
    |> then(fn {taken, cut} -> {taken, Enum.map(cut, &elem(&1, 0).user_id)} end)
  end

  # Cross-tenant, on the maintenance pool: `run/3` refuses where that would
  # read blind (`Repo.maintenance_only/3`).
  defp read(query), do: Repo.cross_tenant(fn -> Repo.maintenance().all(query) end)

  # The strip cutoff of each of `owners` at `now`, as `cutoff/2` computes
  # it: the users with their subscriptions in two reads and the overrides in
  # one (`Billing.trash_retention_days_by_user/1`), whatever the owner count.
  # Cross-tenant like discovery, so only for `run/3`; `cutoff/2` stays
  # tenant-scoped for `TrashPurgeNote`.
  defp cutoffs([], _now), do: %{}

  defp cutoffs(owners, now) do
    days =
      from(u in User, where: u.id in type(^owners, {:array, Ecto.UUID}), preload: :subscription)
      |> read()
      |> Billing.trash_retention_days_by_user()

    Map.new(owners, &{&1, window_cutoff(Map.get(days, &1), now)})
  end

  @doc """
  The strip cutoff for `user_id`'s trash at `now`: the longer of 30 days and
  the owner's plan restore window. Used by `TrashPurgeNote`.
  """
  @spec cutoff(Ecto.UUID.t(), DateTime.t()) :: DateTime.t()
  def cutoff(user_id, now) do
    case Repo.get(User, user_id) do
      %User{} = user -> window_cutoff(Billing.trash_retention_days(user), now)
      nil -> window_cutoff(nil, now)
    end
  end

  # A missing user keeps the 30-day floor.
  defp window_cutoff(days, now), do: DateTime.add(now, -max(@min_days, days || @min_days), :day)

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
