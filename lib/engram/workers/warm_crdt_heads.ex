defmodule Engram.Workers.WarmCrdtHeads do
  @moduledoc """
  Hourly cron: re-warm NULL note heads (`crdt_head`, from the body row). Every CRDT persist
  NULLs the head (`CrdtPersistence.update_v1/4`, plus a trigger on
  `crdt_state` writes), and only `BackfillCrdtHead` fills it back in, so
  without this the cold-reconcile head fast path degrades as notes are
  edited.

  A continuing self-heal, not an `Engram.DataMigration`: heads go NULL on
  every edit, so there is never a final "done". See
  `docs/context/data-migrations-ledger.md`.
  """
  # `states: :incomplete`, as DataMigrationsRunner: two runs never overlap, but
  # a completed run does not swallow the next hourly one.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.DataMigrations
  alias Engram.Workers.BackfillCrdtHead

  # One discovery scan per user plus inserts; the rebuilds run in the
  # BackfillCrdtHead jobs it enqueues. Finite per #1496.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  # Hourly, the jobs carry the cold note ids and check only those. Daily
  # (`"walk" => true`, its own cron entry), each vault with a cold candidate
  # gets the cursor walk instead, which also heals a split no discovery path
  # names by id (`BackfillCrdtHead` moduledoc).
  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    walk = Map.get(args, "walk") == true

    # BackfillCrdtHead has no `unique`: enqueueing while a chain runs would
    # duplicate it. The enqueue count is discarded.
    _ =
      unless DataMigrations.jobs_in_flight?(BackfillCrdtHead),
        do: BackfillCrdtHead.enqueue_all(walk: walk)

    :ok
  end
end
