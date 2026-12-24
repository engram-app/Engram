defmodule Engram.Workers.TrashPurge do
  @moduledoc """
  Paced purge of notes trashed longer ago than the trash window
  (`Engram.Trash`, 28 days; 30 for deletions from before it was shortened): each is STRIPPED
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
  in all, oldest first, one at a time, and stops after `@budget_ms`. A run
  that leaves due notes queues the next one `@every_s` later (one queued at a
  time, `Engram.Jobs`), so a backlog drains at up to 1,200 notes an hour, 600
  for one owner, while each run stays bounded: 10,000 deleted notes take
  about 17 hours. The hourly cron entry starts a drain and restarts a lost
  one. A run where at least half the strips failed queues nothing: an outage
  is retried hourly, not every few minutes.

  The pace guards the database and the vector store. Each strip is a few
  short transactions and one or two index deletes, the calls
  `Engram.Workers.DeleteNoteIndex` already made when the note was trashed
  (there two at a time and unpaced), here one at a time.

  A tenant's window
  is the longer of that and its plan's restore window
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
       (`cutoffs/3`), and keep the owners whose oldest note is due.
    3. Serve the `batch` owners with the oldest due note: read each one's
       due notes from its own index range, at most `per_tenant` plus
       `@held_slack` rows (room for notes held by a `TrashPurgeNote` job).

  So a run reads at most `@owners + 1` walk rows plus `batch * (per_tenant
  + @held_slack)` (6,000) note rows. An owner on a 365-day window with 200k
  not-yet-due notes costs one walk row. The next run resumes at the first
  owner left waiting, else after the walk; a walk that reached the end
  starts over. The cursor also carries whether an owner served earlier in the
  walk has more due notes, so the drain goes on past the walk's end.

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
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Jobs
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Trash
  alias Engram.Workers.TrashPurgeNote

  require Logger

  @owners 1_000
  @held_slack 10
  @per_tenant 50
  @batch 100
  @budget_ms :timer.minutes(2)
  @every_s 300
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
  def run(batch, per_tenant, owners \\ @owners, budget_ms \\ @budget_ms) do
    Repo.maintenance_only(
      "trash_purge",
      "RLS is enforced and no maintenance pool is configured, so discovery would read zero rows",
      fn -> purge({batch, per_tenant, owners}, budget_ms) end
    )
  end

  defp purge(caps, budget_ms) do
    now = DateTime.utc_now()
    deadline = System.monotonic_time(:millisecond) + budget_ms
    found = discover(now, Trash.switch_at(), caps)

    {results, unreached} = strip_until(found.taken, deadline, [])
    counts = Enum.frequencies(results)

    waiting = found.waiting ++ Enum.map(unreached, fn {note, _cutoff} -> note.user_id end)
    left? = resume(found.window, waiting, found.next, found.more?)
    if left? and mostly_stripped?(counts), do: queue_next()

    Logger.info(
      "trash_purge stripped=#{counts[:stripped] || 0} kept=#{counts[:kept] || 0} " <>
        "failed=#{counts[:failed] || 0} handed_off=#{counts[:handed_off] || 0}",
      Metadata.with_category(:info, :oban, [])
    )

    :ok
  end

  # Strips `notes` in order until `deadline` (at least one, so every run gets
  # somewhere). Returns the results and the notes not reached.
  defp strip_until([], _deadline, results), do: {results, []}

  defp strip_until([{note, cutoff} | rest], deadline, results) do
    results = [purge_one(note, cutoff) | results]

    if System.monotonic_time(:millisecond) >= deadline,
      do: {results, rest},
      else: strip_until(rest, deadline, results)
  end

  # A few bad notes do not stop a drain; an outage does.
  defp mostly_stripped?(counts) do
    failed = Map.get(counts, :failed, 0) + Map.get(counts, :handed_off, 0)
    failed == 0 or Map.get(counts, :stripped, 0) > failed
  end

  # A failed insert is not fatal: the hourly cron entry starts a new drain.
  defp queue_next do
    _ = %{} |> new(schedule_in: @every_s) |> Oban.insert()
    :ok
  end

  # The run's notes, oldest first, as `{note, owner_cutoff}`: at most
  # `per_tenant` per owner and `batch` in all (see the moduledoc's steps),
  # with what `resume/4` needs: the owners walked, those left waiting, the
  # owner after the walk, and whether a served owner has more due notes (this
  # run's or, from the cursor, an earlier one's in the same walk).
  defp discover(now, switch_at, {batch, per_tenant, owners}) do
    scan_cutoff = window_cutoff(nil, now, switch_at)
    cursor = Cursor.get(@cursor) || %{}
    {window, next} = walk(cursor["user_id"], owners)

    due = for {owner, oldest} <- window, DateTime.before?(oldest, scan_cutoff), do: owner
    cutoffs = cutoffs(due, now, switch_at)

    {served, waiting} =
      window
      |> Enum.filter(fn {owner, oldest} ->
        Map.has_key?(cutoffs, owner) and DateTime.before?(oldest, cutoffs[owner])
      end)
      |> Enum.sort_by(&elem(&1, 1), DateTime)
      |> Enum.split(batch)

    {taken, cut, more?} = take(served, cutoffs, batch, per_tenant)

    %{
      taken: taken,
      window: window,
      waiting: Enum.map(waiting, &elem(&1, 0)) ++ cut,
      next: next,
      more?: more? or cursor["more"] == true
    }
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
  # not reached this run: not served, or served but cut by the batch cap or
  # the time budget), else at the owner after the walk; a walk that reached
  # the end starts over. True when there is more to do: owners not walked
  # yet, or due notes left behind (`more?`, kept in the cursor until the walk
  # ends, since the owner holding them may sit in an earlier window).
  defp resume(window, waiting, next, more?) do
    left = MapSet.new(waiting)

    case Enum.find(window, &MapSet.member?(left, elem(&1, 0))) || {next, nil} do
      {nil, _} ->
        :ok = Cursor.reset(@cursor)
        more?

      {owner, _} ->
        :ok = Cursor.put(@cursor, %{"user_id" => owner, "more" => more?})
        true
    end
  end

  # Each served owner's due notes from its own index range, oldest first,
  # less those a `TrashPurgeNote` job holds: `per_tenant` an owner and
  # `batch` in all, oldest first across owners. Also returns the owners with
  # a free due note the `batch` cap cut, so `resume/4` keeps them waiting, and
  # whether an owner has due notes past its `per_tenant` share.
  defp take([], _cutoffs, _batch, _per_tenant), do: {[], [], false}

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

    by_owner = rows |> Enum.filter(&MapSet.member?(free, &1.id)) |> Enum.group_by(& &1.user_id)
    read = Enum.frequencies_by(rows, & &1.user_id)

    # A full read may hide more behind held notes; an owner with no free note
    # never counts, or its held ones would keep the drain going for nothing.
    more? =
      Enum.any?(by_owner, fn {owner, notes} ->
        length(notes) > per_tenant or read[owner] >= per_tenant + @held_slack
      end)

    by_owner
    |> Enum.flat_map(fn {owner, notes} ->
      notes
      |> Enum.sort_by(& &1.deleted_at, DateTime)
      |> Enum.take(per_tenant)
      |> Enum.map(&{&1, Map.fetch!(cutoffs, owner)})
    end)
    |> Enum.sort_by(&elem(&1, 0).deleted_at, DateTime)
    |> Enum.split(batch)
    |> then(fn {taken, cut} -> {taken, Enum.map(cut, &elem(&1, 0).user_id), more?} end)
  end

  # Cross-tenant, on the maintenance pool: `run/3` refuses where that would
  # read blind (`Repo.maintenance_only/3`).
  defp read(query), do: Repo.cross_tenant(fn -> Repo.maintenance().all(query) end)

  # The strip cutoff of each of `owners` at `now`, as `cutoff/2` computes
  # it: the users with their subscriptions in two reads and the overrides in
  # one (`Billing.trash_retention_days_by_user/1`), whatever the owner count.
  # Cross-tenant like discovery, so only for `run/3`; `cutoff/2` stays
  # tenant-scoped for `TrashPurgeNote`.
  defp cutoffs([], _now, _switch_at), do: %{}

  defp cutoffs(owners, now, switch_at) do
    days =
      from(u in User, where: u.id in type(^owners, {:array, Ecto.UUID}), preload: :subscription)
      |> read()
      |> Billing.trash_retention_days_by_user()

    Map.new(owners, &{&1, window_cutoff(Map.get(days, &1), now, switch_at)})
  end

  @doc """
  The strip cutoff for `user_id`'s trash at `now`: the longer of the standard
  window (`Engram.Trash`) and
  the owner's plan restore window. Used by `TrashPurgeNote`.
  """
  @spec cutoff(Ecto.UUID.t(), DateTime.t()) :: DateTime.t()
  def cutoff(user_id, now) do
    days =
      case Repo.get(User, user_id) do
        %User{} = user -> Billing.trash_retention_days(user)
        nil -> nil
      end

    window_cutoff(days, now, Trash.switch_at())
  end

  # The standard window is the floor; a missing user (nil) gets it.
  defp window_cutoff(days, now, switch_at) do
    [days || Trash.days(), Trash.days()]
    |> Enum.map(&Trash.cutoff(now, &1, switch_at))
    |> Enum.min(DateTime)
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
