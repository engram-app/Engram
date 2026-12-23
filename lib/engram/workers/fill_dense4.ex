defmodule Engram.Workers.FillDense4 do
  @moduledoc """
  Gives every stored point its 4-bit vector, copied from the 16-bit one the
  server already holds: no embedding, so no cost. Off without its flags.
  Runbook: `docs/context/qdrant-4bit-vectors.md`.

    * `dense4_add`: adds the empty vector (`Qdrant.add_turbo4_vector/1`).
    * `dense4_fill`: copies, then counts the points still without one. 0 is
      `verified`, which searches need before they read it
      (`Engram.Vector.DenseVectors`).

  ## No stale vector, no point brought back

  The empty vector is moved on disk first. The copy starts once every node has
  written both vectors for 10 minutes, so no write that began before is still
  under way. From then on an edit stores
  both itself. A page is written with a filter the server checks as it applies
  it: a point that got its 4-bit vector since the page was read is skipped, not
  overwritten with the older copy. The request only updates points, so a
  deleted one stays deleted: the server answers 404 and the page is read again.

  A node that writes one vector starts the wait and the walk over, and takes a
  verification back (`DenseVectors.write_names/1`). So does a fill nobody ran
  for 10 minutes, the verification aside: its count is taken again.

  ## Pace

  An hourly cron entry starts one job fleet-wide, which snoozes between hops of
  20 s. Before each page: the flag, the rebuild's disk, queue and optimizer
  gate (`Rebuild.qdrant_open?/0`, 75% disk), and room in Qdrant's memory
  (`Rebuild.memory_room?/0`): each copy adds a 128-byte binary one that stays
  in RAM, about 245 MB for 1.92M points. `dense4_fill_points_per_s` sets the
  speed. The place is one `Engram.Maintenance.Cursor` row; a page copied
  twice after a crash is skipped by the server. Once verified, the hourly run
  counts again, and any point found missing starts a new walk.
  """
  use Oban.Worker,
    queue: :rebuild,
    priority: 5,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Backfill.PacedChain
  alias Engram.Cluster.Readiness
  alias Engram.DataMigration
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Rebuild
  alias Engram.ServiceConfig
  alias Engram.Vector.DenseVectors
  alias Engram.Vector.Qdrant
  alias Engram.Vector.QdrantLayout

  require Logger

  @page 64
  @hop_ms 20_000
  @gap_s 1
  @wait_s 60
  @dual_s 10 * 60
  @tries 3
  @points_per_s 250

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  # Options: `:now` (unix seconds), `:hop_ms`, and `Readiness.peers_report/4`'s.
  @spec run(keyword()) :: :ok | {:snooze, pos_integer()}
  def run(opts \\ []) do
    add? = flag?(:dense4_add)
    fill? = flag?(:dense4_fill)

    if add?, do: add(Qdrant.collection_name())
    if fill?, do: fill(Qdrant.collection_name(), opts), else: :ok
  end

  defp add(col) do
    with {:ok, names} <- Qdrant.dense_vectors_stored(col),
         :ok <- if(QdrantLayout.turbo4() in names, do: :ok, else: DenseVectors.forget_fill(col)),
         :ok <- Qdrant.add_turbo4_vector(col) do
      :ok
    else
      {:error, reason} -> warn("the 4-bit vector was not added", reason)
    end
  end

  defp fill(col, opts) do
    both = [QdrantLayout.float16(), QdrantLayout.turbo4()]

    case Qdrant.dense_vectors_stored(col) do
      {:ok, ^both} -> col |> row() |> step(col, opts)
      # Not added yet, or the 16-bit vector is gone and nothing is left to copy.
      {:ok, _one} -> :ok
      {:error, reason} -> warn("the collection was not read", reason)
    end
  end

  # Another collection's row says nothing about this one.
  defp row(col) do
    with nil <- DenseVectors.fill_state(col) do
      row = %{
        "collection" => col,
        "state" => "filling",
        "offset" => nil,
        "dual_at" => nil,
        "seen_at" => nil,
        "copied" => 0,
        "on_disk" => false
      }

      :ok = Cursor.put(DenseVectors.cursor(), row)
      row
    end
  end

  defp step(%{"state" => "verified"} = row, col, _opts), do: recount(row, col)

  defp step(row, col, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    cond do
      not row["on_disk"] ->
        on_disk(row, col)

      not all_dual?(opts) ->
        info("4-bit fill waits: a node does not write both vectors yet", row)
        store(row, col, %{"dual_at" => nil, "offset" => nil}, @wait_s)

      row["dual_at"] == nil or not watched?(row, now) ->
        info("4-bit fill starts in 10 minutes: every node writes both vectors", row)
        store(row, col, %{"dual_at" => now, "seen_at" => now, "offset" => nil}, @wait_s)

      now - row["dual_at"] < @dual_s ->
        store(row, col, %{"seen_at" => now}, @wait_s)

      true ->
        hop(row, col, now, opts)
    end
  end

  # A wait counts only while this job keeps asking the nodes. With the fill off
  # for a day, an older release may have come and gone unseen.
  defp watched?(row, now), do: now - (row["seen_at"] || 0) <= @dual_s

  defp all_dual?(opts) do
    peer_opts = Keyword.drop(opts, [:now, :hop_ms])

    DenseVectors.dual_writes() == 1 and
      Readiness.peers_report(DenseVectors, :dual_writes, 1, peer_opts) == :ok
  end

  defp hop(row, col, now, opts) do
    deadline = opts |> Keyword.get(:hop_ms, @hop_ms) |> PacedChain.deadline()

    case pages(col, row["offset"], row["copied"], deadline) do
      {:walked, copied} ->
        walked = Map.merge(row, %{"copied" => copied, "offset" => nil, "seen_at" => now})
        finish(row, walked, col, opts)

      {:stopped, offset, copied, wait_s} ->
        info("4-bit fill progress", %{row | "copied" => copied})
        store(row, col, %{"offset" => offset, "copied" => copied, "seen_at" => now}, wait_s)
    end
  end

  defp pages(col, offset, copied, deadline) do
    started = System.monotonic_time(:millisecond)

    cond do
      # The next run sees the flag off and ends the job.
      not flag?(:dense4_fill) ->
        {:stopped, offset, copied, @gap_s}

      not (Rebuild.qdrant_open?() and Rebuild.memory_room?()) ->
        {:stopped, offset, copied, @wait_s}

      true ->
        case copy_page(col, offset, @tries) do
          {:ok, nil, n} ->
            {:walked, copied + n}

          {:ok, next, n} ->
            if PacedChain.past?(deadline) do
              {:stopped, next, copied + n, @gap_s}
            else
              pause(n, started)
              pages(col, next, copied + n, deadline)
            end

          {:error, reason} ->
            :ok = warn("4-bit fill page failed, tried again later", reason)
            {:stopped, offset, copied, @wait_s}
        end
    end
  end

  defp pause(n, started) do
    rate = ServiceConfig.get(:dense4_fill_points_per_s, @points_per_s)
    took = System.monotonic_time(:millisecond) - started
    Process.sleep(max(div(n * 1000, rate) - took, 0))
  end

  defp copy_page(col, offset, tries) do
    with {:ok, %{points: points, next_page_offset: next}} <- read_page(col, offset) do
      case write_page(col, points) do
        :ok -> {:ok, next, length(points)}
        # A point of the page was deleted since it was read.
        {:error, {404, _}} when tries > 1 -> copy_page(col, offset, tries - 1)
        error -> error
      end
    end
  end

  defp read_page(col, offset) do
    Qdrant.scroll(col,
      filter: DenseVectors.missing_filter(),
      with_vector: [QdrantLayout.float16()],
      limit: @page,
      offset: offset
    )
  end

  defp write_page(_col, []), do: :ok

  defp write_page(col, points) do
    copies =
      for %{"id" => id, "vector" => %{} = vector} <- points,
          do: %{id: id, vector: DenseVectors.stored(vector, [QdrantLayout.turbo4()])}

    Qdrant.update_vectors(col, copies, DenseVectors.lacks_turbo4())
  end

  defp finish(old, walked, col, opts) do
    verified = %{walked | "state" => "verified"}

    case missing(col) do
      {:ok, 0} ->
        if all_dual?(opts) and DenseVectors.move_fill(col, old, verified),
          do: recount(verified, col),
          else: {:snooze, @wait_s}

      {:ok, n} ->
        info("4-bit fill walks again: points missing the 4-bit vector = #{n}", walked)
        store(old, col, walked, @wait_s)

      {:error, reason} ->
        :ok = warn("4-bit fill count failed, tried again later", reason)
        store(old, col, walked, @wait_s)
    end
  end

  # Also right after the row turned `verified`: only from then on does a node
  # that writes one vector take it back, and this count sees what came before.
  defp recount(row, col) do
    case missing(col) do
      {:ok, 0} ->
        info("4-bit fill verified: points missing the 4-bit vector = 0", row)

      {:ok, n} ->
        :ok = warn("4-bit fill starts over: points missing the 4-bit vector = #{n}", :incomplete)
        store(row, col, DenseVectors.restarted(row), @wait_s)

      {:error, reason} ->
        warn("4-bit fill count failed, tried again later", reason)
    end
  end

  defp missing(col), do: Qdrant.count(col, DenseVectors.missing_filter())

  # Before the first copy, while the vector is empty: Qdrant creates it in RAM,
  # and 1.9M copies of 516 bytes are about 1 GB.
  defp on_disk(row, col) do
    case Qdrant.put_on_disk(col, QdrantLayout.turbo4()) do
      :ok ->
        store(row, col, %{"on_disk" => true}, @wait_s)

      {:error, reason} ->
        warn("the 4-bit vector was not moved on disk, tried again in an hour", reason)
    end
  end

  # A row changed by another run is left as it is; the next run reads it.
  defp store(row, col, changes, wait_s) do
    _ = DenseVectors.move_fill(col, row, Map.merge(row, changes))
    {:snooze, wait_s}
  end

  defp flag?(key), do: ServiceConfig.get(key, false) == true

  defp info(what, row) do
    Logger.info(
      what,
      DataMigration.progress_metadata(collection: row["collection"], total_count: row["copied"])
    )
  end

  defp warn(what, reason) do
    Logger.warning(
      what,
      Metadata.with_category(:warning, :data, reason: Metadata.safe_reason(reason))
    )
  end
end
