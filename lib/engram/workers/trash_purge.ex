defmodule Engram.Workers.TrashPurge do
  @moduledoc """
  Daily backstop for `Engram.Workers.TrashPurgeOwner`, which erases one
  owner's expired trash and is normally scheduled when a note is trashed. This
  makes sure each owner whose oldest trash expires before the next sweep has a
  job at that expiry (now, if it has passed): one whose schedule failed, whose
  job was discarded, or whose job is parked too late because the owner's window
  got shorter. Looking `@ahead_s` ahead means trash without a job is still
  erased on time, not found late. It erases nothing itself.

  Also queued at boot (`Engram.Application.boot_sweep_child/1`), so trash that
  expires between a deploy and the next daily run is covered.

  Walks every owner with trash, `@owners` a page, one index descent of
  `notes_trashed_user_deleted_at` each (one row per owner, whatever its
  backlog), and loads a page's windows in a fixed number of queries.

  Dark: does nothing (no query past the flag read) unless the flags-only
  `trash_purge` key is `true`.

  Tenancy: cross-tenant, on `Repo.maintenance()` (refused where RLS is
  enforced with no maintenance pool, `Repo.maintenance_only/3`).
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Logger.Metadata
  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Trash
  alias Engram.Workers.TrashPurgeOwner

  require Logger

  @owners 1_000
  # A day to the next sweep, plus slack for a late one.
  @ahead_s 26 * 3600
  @first_uuid "00000000-0000-0000-0000-000000000000"

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if ServiceConfig.get(:trash_purge, false) == true, do: run(), else: :ok
  end

  @doc false
  def run(owners \\ @owners) do
    Repo.maintenance_only(
      "trash_purge",
      "RLS is enforced and no maintenance pool is configured, so discovery would read zero rows",
      fn ->
        by = DateTime.add(DateTime.utc_now(), @ahead_s)
        {seen, due} = sweep(nil, owners, by, Trash.switch_at(), {0, 0})

        Logger.info(
          "trash_purge sweep owners=#{seen} scheduled=#{due}",
          Metadata.with_category(:info, :oban, [])
        )
      end
    )
  end

  # `by`: owners whose oldest trash expires before it get a job.
  defp sweep(start, owners, by, switch_at, {seen, due}) do
    {window, next} = walk(start, owners)
    standard = Trash.purge_cutoff(by, nil, switch_at)
    old = Enum.filter(window, fn {_owner, oldest} -> DateTime.before?(oldest, standard) end)
    days = window_days(Enum.map(old, &elem(&1, 0)))

    soon =
      Enum.filter(old, fn {owner, oldest} ->
        DateTime.before?(oldest, Trash.purge_cutoff(by, days[owner], switch_at))
      end)

    Enum.each(soon, fn {owner, oldest} ->
      TrashPurgeOwner.schedule(owner, oldest, days[owner], switch_at)
    end)

    counts = {seen + length(window), due + length(soon)}
    if next, do: sweep(next, owners, by, switch_at, counts), else: counts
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

  # Cross-tenant, on the maintenance pool: `run/1` refuses where that would
  # read blind (`Repo.maintenance_only/3`).
  defp read(query), do: Repo.cross_tenant(fn -> Repo.maintenance().all(query) end)

  # Each owner's restore window in days: the users with their subscriptions in
  # two reads and the overrides in one, whatever the owner count.
  defp window_days([]), do: %{}

  defp window_days(owners) do
    from(u in User, where: u.id in type(^owners, {:array, Ecto.UUID}), preload: :subscription)
    |> read()
    |> Billing.trash_retention_days_by_user()
  end
end
