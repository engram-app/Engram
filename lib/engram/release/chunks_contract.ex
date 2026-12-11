defmodule Engram.Release.ChunksContract do
  @moduledoc """
  Release R5's owner-run boot step, the contract of retiring `chunks`:
  finishes the `chunks` to `chunk_points` copy where it is still open, then
  drops the `chunks` table and its counter trigger function, with the
  statements of migration 20261210120000 (kept there so the migration-gates
  reference check sees the drop; this module parses the file, it never
  loads it, `BootStep.migration_statements/1`).

  It is an `Engram.Release.BootStep` (ledger `chunks_contract` v1, flag
  `chunks_contract`, default on, never fails boot), run after release P's
  step. Before any DDL it checks, and defers when one fails (the ledger
  stays open, the next boot retries, boot continues):

    * the rollback floor is at or above `reads_release/0`, R4 (0.111.0,
      Engram#2824): the first release that neither reads nor writes
      `chunks` on SaaS. 0.107.1 to 0.110.0 delete a note's `chunks` rows on
      re-index, trash strip, CleanupVault and hard delete, so a rollback to
      one of them would fail those paths on a dropped table
      (`floor_test.exs` pins R4's merge commit in
      `priv/release_floor_contains`);
    * every `chunks` row of a live note has a `chunk_points` twin. Where the
      `chunk_points_backfill` ledger is done (SaaS, closed 2026-12-05) this
      is taken as proven and costs no query: a coverage scan of prod's
      `chunks` would not fit the boot budget, and the operator runs it
      read-only before the release instead (the R5 plan's V3). Where it is
      open (a self-host that never ran the copy, or one that set the
      0.107.0 write-stop latch without copying, which R4's
      `ChunkRows.copied?/0` read as done), the step copies the missing twins
      itself, 5,000 rows a statement, as many as the boot budget allows,
      then recounts the copied notes' counters (`ChunkRows.recount!/2`) and
      closes the copy ledger, which R4 reads (`ChunkRows.copied?/0`), so a
      rollback to R4 never touches the dropped table. What the budget leaves is copied on the next boot (a warning names
      it). Run through the maintenance credential where one is configured
      (`BootStep.cross_tenant/2`): FORCE RLS hides every row from the
      migrator.

  Then, in order, each statement once per boot: the three foreign keys
  (each a short lock on one hot parent under the 5 s `lock_timeout`), the
  table (ACCESS EXCLUSIVE on `chunks`, which nothing reads), then the
  function. The table and key drops retry a lock timeout
  (`BootStep.exclusive/5`). All are idempotent, so a deferred step resumes
  from any point.
  """

  alias Engram.DataMigrations
  alias Engram.Indexing.ChunkRows
  alias Engram.Logger.Metadata
  alias Engram.Release.{BootStep, Floor}
  require Logger

  @migration_file "priv/repo/migrations/20261210120000_drop_chunks_table_drops.exs"

  # R4: no SaaS read or write of `chunks` (Engram#2824, merge commit
  # 64a477f2c, released as 0.111.0).
  @reads_release "release-v0.111.0"

  # The copy's ledger as R4 named it (`Engram.DataMigrations.ChunkPoints`,
  # deleted in this release).
  @copy_ledger {"chunk_points_backfill", 1}

  # Notes a `ChunkRows.recount!/2` call takes at once.
  @recount_batch 5_000

  @table_exists "SELECT to_regclass('public.chunks') IS NOT NULL"

  # Without a maintenance credential the copy runs as the migrator, which
  # FORCE RLS filters to nothing unless it is a superuser (a self-host's
  # usual setup) or BYPASSRLS: then the copy and its work-left probe would
  # both see zero rows and the drop would lose every uncopied row. Defer
  # instead (an error line) until the operator sets a maintenance credential
  # or migrates as a superuser.
  @migrator_sees_all "SELECT NOT row_security_active('public.chunks'::regclass)"

  @doc "The first release that neither reads nor writes `chunks` on SaaS (see the moduledoc)."
  @spec reads_release() :: String.t()
  def reads_release, do: @reads_release

  @doc "The ledger name."
  def name, do: "chunks_contract"

  @doc "The step, for `Engram.Release.boot_steps/0`."
  @spec step() :: BootStep.t()
  def step do
    %BootStep{name: name(), version: 1, flag: :chunks_contract, apply: &contract/1}
  end

  @doc "The migration's `@statements`, in order (see the migration's moduledoc)."
  @spec statements() :: [String.t(), ...]
  def statements, do: BootStep.migration_statements(@migration_file)

  @doc """
  `statements/0` split into `{copy, left, notes, drops}`: the copy batch,
  the work-left probe, the copied notes' ids, then the DDL in order.
  """
  @spec split([String.t()]) :: {String.t(), String.t(), String.t(), [String.t(), ...]}
  def split([copy, left, notes | [_ | _] = drops]), do: {copy, left, notes, drops}

  defp contract(session) do
    {copy, left, notes, drops} = split(statements())

    with :ok <- floor(),
         :ok <- copied(session, copy, left, notes) do
      drop(session, drops)
    end
  end

  # Every DDL statement but the function drop takes ACCESS EXCLUSIVE on
  # `chunks` (and a short lock on the key's parent): retried on a lock
  # timeout. The function drop locks only the function.
  defp drop(session, drops) do
    Enum.reduce_while(drops, :ok, fn sql, :ok ->
      case BootStep.exclusive(session, sql, name(), "drop") do
        :ok -> {:cont, :ok}
        defer -> {:halt, defer}
      end
    end)
  end

  # `:contract_floors` (test config only): `:hold` keeps the drop waiting
  # (config/test.exs: `mix test`'s pre-suite migrate never contracts the
  # shared test DB), `:assume` is for tests that run the drop itself.
  defp floor do
    case Application.get_env(:engram, :contract_floors, :enforce) do
      :assume -> :ok
      :hold -> deferred("floor_held")
      :enforce -> if Floor.at_least?(@reads_release), do: :ok, else: below_floor()
    end
  end

  defp below_floor do
    Logger.warning(
      "chunks_contract floor=#{Floor.tag()} below #{@reads_release}; the drop waits for it",
      Metadata.with_category(:warning, :boot, migration: name())
    )

    {:defer, "floor_below=#{@reads_release}"}
  end

  defp copied(session, copy, left, notes) do
    {ledger, version} = @copy_ledger

    cond do
      DataMigrations.done?(ledger, version) -> :ok
      # A rerun after the table drop (the function drop deferred): nothing to copy.
      not table?(session) -> close_copy()
      not sees_every_tenant?(session) -> waiting("copy_blind", :rls_filters_migrator)
      true -> copy_rest(session, copy, left, notes, 0)
    end
  end

  defp table?(session) do
    match?({:ok, %{rows: [[true]]}}, BootStep.query(session, @table_exists))
  end

  defp sees_every_tenant?(session) do
    Application.get_env(:engram, :maintenance_repo_enabled, false) or
      match?({:ok, %{rows: [[true]]}}, BootStep.query(session, @migrator_sees_all))
  end

  # Copy batches until one inserts nothing, then check for rows left (a
  # skipped lock, the budget). None left: recount and go on to the drop.
  defp copy_rest(session, copy, left, notes, total) do
    case BootStep.cross_tenant(session, fn repo -> repo.query!(copy).num_rows end) do
      {:ok, 0} -> after_copy(session, left, notes, total)
      {:ok, n} -> copy_rest(session, copy, left, notes, total + n)
      # The rest is the next boot's: a warning, not a failure.
      {:error, :boot_budget_spent} -> deferred("copy_left copied=#{total}")
      {:error, e} -> waiting("copy failed after copied=#{total}", e)
    end
  end

  defp after_copy(session, left, notes, total) do
    case BootStep.cross_tenant(session, fn repo -> repo.query!(left).rows end) do
      {:ok, [[false]]} -> recount(session, notes, total)
      {:ok, [[true]]} -> deferred("copy_left copied=#{total}")
      {:error, e} -> waiting("copy check failed copied=#{total}", e)
    end
  end

  defp recount(session, notes, total) do
    result =
      BootStep.cross_tenant(session, fn repo ->
        repo.query!(notes).rows
        |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end)
        |> Enum.chunk_every(@recount_batch)
        |> Enum.reduce(0, fn ids, n -> n + ChunkRows.recount!(ids, repo) end)
      end)

    case result do
      {:ok, n} ->
        Logger.info(
          "chunks_contract copy done copied=#{total} recounted=#{n}",
          Metadata.with_category(:info, :boot, migration: name())
        )

        close_copy()

      {:error, e} ->
        waiting("recount failed copied=#{total}", e)
    end
  end

  # Closes the copy ledger before any drop. R4, the rollback floor, reads it
  # (`ChunkRows.copied?/0`): left open, a rollback to R4 deletes from the
  # dropped table on every re-index, trash strip and hard delete, and its
  # hourly `chunk_points_backfill` walk reads it. A raise is the step's
  # deferral (`BootStep`), so nothing is dropped with the ledger open.
  defp close_copy do
    {ledger, version} = @copy_ledger
    :ok = DataMigrations.mark_done(ledger, version)
  end

  # A warning: the install is not ready yet (the floor, a copy the budget
  # cut short), not broken.
  defp deferred(reason) do
    Logger.warning(
      "chunks_contract #{reason}; the drop waits for it",
      Metadata.with_category(:warning, :boot, migration: name())
    )

    {:defer, reason}
  end

  # An error line (alertable): a statement failed; the drop waits and the
  # ledger stays open.
  defp waiting(reason, e) do
    Logger.error(
      "chunks_contract #{reason}; the drop waits for it",
      Metadata.with_category(:error, :boot, migration: name(), reason: Metadata.safe_reason(e))
    )

    {:defer, reason}
  end
end
