defmodule Engram.Workers.PurgeEmptyPoints do
  @moduledoc """
  Deletes the stored points that hold no vector (`Engram.Indexing.EmptyPoints`).
  No embedding, so no cost. Off without its flags. Runbook:
  `docs/context/qdrant-empty-points.md`.

    * `empty_point_purge` alone: logs how many there are, deletes nothing.
    * with `empty_point_purge_confirm` (`no-undo:<collection>`): deletes them,
      once every node has left such points out for 10 minutes
      (`EmptyPoints.skipping/0`), so none is still writing one.

  ## Never a point with a vector, never a row that reads as lost

  A page of points is read, then their rows are marked `no_point` and
  committed, and only then are the marked ones deleted, by a filter the server
  checks as it deletes: a point that got a dense vector since the page was read
  stays, and its row's mark is taken back. A crash between the two leaves
  marked rows whose points the next walk finds again.

  Left alone: a point no row names (`OrphanSweep`'s), one whose note is being
  written at that moment (the next walk's), and one whose row has no text
  checksum (`ChunkRows.mark_no_point!/1`).

  ## Pace

  As `Engram.Workers.FillDense4`: an hourly cron entry starts one job
  fleet-wide, which snoozes between hops of 20 s. Before each page: the flags,
  this node's own switch and the rebuild's disk, queue and optimizer gate
  (`Rebuild.qdrant_open?/0`). The place is one `Engram.Maintenance.Cursor` row.
  With the flags left on, each hourly run walks what is left.
  """
  use Oban.Worker,
    queue: :rebuild,
    priority: 5,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Backfill.PacedChain
  alias Engram.Cluster.Readiness
  alias Engram.DataMigration
  alias Engram.Indexing.ChunkRows
  alias Engram.Indexing.EmptyPoints
  alias Engram.KeywordStore.DropOrder
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Rebuild
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  require Logger

  @cursor "empty_points"
  @page 256
  @hop_ms 20_000
  @wait_s 60
  @points_per_s 250

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  # Options: `:now` (unix seconds), `:hop_ms`, and `Readiness.peers_report/4`'s.
  @spec run(keyword()) :: :ok | {:snooze, pos_integer()}
  def run(opts \\ []) do
    col = Qdrant.collection_name()

    cond do
      not on?() -> :ok
      confirmed?(col) -> col |> row() |> step(col, opts)
      true -> count(col, "nothing is deleted without the confirmation")
    end
  end

  defp on?, do: ServiceConfig.get(:empty_point_purge, false) == true

  defp confirmed?(col),
    do: DropOrder.confirms?(ServiceConfig.get(:empty_point_purge_confirm, nil), col)

  # Another collection's row says nothing about this one.
  defp row(col) do
    case Cursor.get(@cursor) do
      %{"collection" => ^col} = row ->
        row

      _ ->
        %{
          "collection" => col,
          "offset" => nil,
          "skipping_at" => nil,
          "seen_at" => nil,
          "deleted" => 0
        }
    end
  end

  defp step(row, col, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    case PacedChain.fleet_wait(all_skipping?(opts), row["skipping_at"], row["seen_at"], now) do
      # Not asked again before the next hourly run: a switch goes on by a PR.
      :behind ->
        info("empty points stay: a node still writes them", row)
        _ = store(row, %{"skipping_at" => nil})
        :ok

      :start ->
        info("empty points are deleted in 10 minutes: every node leaves them out", row)
        store(row, %{"skipping_at" => now, "seen_at" => now}, @wait_s)

      :wait ->
        store(row, %{"seen_at" => now}, @wait_s)

      :go ->
        hop(row, col, now, opts)
    end
  end

  defp all_skipping?(opts) do
    EmptyPoints.skipping() == 1 and
      Readiness.peers_report(EmptyPoints, :skipping, 1, Keyword.drop(opts, [:now, :hop_ms])) ==
        :ok
  end

  defp hop(row, col, now, opts) do
    deadline = opts |> Keyword.get(:hop_ms, @hop_ms) |> PacedChain.deadline()

    job = %{
      on?: fn -> on?() and confirmed?(col) and EmptyPoints.skipping() == 1 end,
      open?: &Rebuild.qdrant_open?/0,
      page: &delete_page(col, &1),
      failed: &warn("empty points page failed, tried again later", &1),
      per_s: @points_per_s
    }

    case PacedChain.pages(row["offset"], row["deleted"], deadline, job) do
      {:walked, deleted} ->
        row = store(row, %{"offset" => nil, "deleted" => deleted, "seen_at" => now})
        info("empty points walked to the end", row)
        count(col, "what is left has no row, or was busy")

      {:stopped, offset, deleted, wait_s} ->
        changes = %{"offset" => offset, "deleted" => deleted, "seen_at" => now}
        info("empty points progress", Map.merge(row, changes))
        store(row, changes, wait_s)
    end
  end

  defp delete_page(col, offset) do
    with {:ok, dense, empty} <- empty_filter(col),
         {:ok, %{points: points, next_page_offset: next}} <-
           Qdrant.scroll(col, filter: empty, limit: @page, offset: offset),
         ids = for(%{"id" => id} <- points, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid),
         marked = ChunkRows.mark_no_point!(ids),
         :ok <- delete(col, marked, empty),
         {:ok, left} <- Qdrant.retrieve(col, marked, with_vector: dense) do
      held = for %{qdrant_id: id, vector: [_ | _]} <- left, do: id
      :ok = ChunkRows.clear_no_point!(held)
      {:ok, next, length(marked) - length(held)}
    end
  end

  defp delete(_col, [], _empty), do: :ok

  defp delete(col, ids, empty),
    do: Qdrant.delete_matching(col, Map.put(empty, :must, [%{has_id: ids}]))

  # The names are read for every page: the 4-bit vector may be added, or the
  # 16-bit one dropped, meanwhile, and a point with any of them must stay.
  defp empty_filter(col) do
    case Qdrant.dense_vectors_stored(col) do
      {:ok, [_ | _] = dense} -> {:ok, dense, EmptyPoints.filter(dense)}
      {:ok, []} -> {:error, :no_dense_vector}
      {:error, reason} -> {:error, reason}
    end
  end

  defp count(col, note) do
    with {:ok, _dense, empty} <- empty_filter(col),
         {:ok, n} <- Qdrant.count(col, empty),
         {:ok, all} <- Qdrant.count(col, %{}) do
      Logger.info(
        "empty points counted: #{n} of #{all} hold no vector (#{note})",
        DataMigration.progress_metadata(collection: col, total_count: n)
      )
    else
      {:error, reason} -> warn("empty points were not counted", reason)
    end
  end

  defp store(row, changes) do
    row = Map.merge(row, changes)
    :ok = Cursor.put(@cursor, row)
    row
  end

  defp store(row, changes, wait_s) do
    _ = store(row, changes)
    {:snooze, wait_s}
  end

  defp info(what, row) do
    Logger.info(
      what,
      DataMigration.progress_metadata(collection: row["collection"], total_count: row["deleted"])
    )
  end

  defp warn(what, reason) do
    Logger.warning(
      what,
      Metadata.with_category(:warning, :data, reason: Metadata.safe_reason(reason))
    )
  end
end
