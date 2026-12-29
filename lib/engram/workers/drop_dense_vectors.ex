defmodule Engram.Workers.DropDenseVectors do
  @moduledoc """
  Deletes the stored 16-bit dense vectors once the 4-bit ones serve every
  search, when the reviewed flags file orders it (`dense_vector_drop` and
  `dense_vector_drop_confirm`). NO UNDO: getting them back is a paid re-embed
  or a restored backup. How it starts, waits, refuses and runs once:
  `Engram.Vector.VectorDrop`. Runbook: `docs/context/qdrant-4bit-vectors.md`.

  Its own checks, at every look: searches on this node read the 4-bit vector
  (which takes both flags and a verified fill), that vector is on disk, and a
  count taken now finds no point without it. Every node must read it too
  (`DenseVectors.float16_unused/0`).

  The delete lowers the collection's segment cap first (`Qdrant.drop_vector/4`).
  Every look, flags or not, makes the cap fit the vectors that are there: after
  a delete that did not happen the next one puts it back.
  """
  @behaviour Engram.Vector.VectorDrop

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Vector.DenseVectors
  alias Engram.Vector.Qdrant
  alias Engram.Vector.QdrantLayout
  alias Engram.Vector.VectorDrop

  require Logger

  @cursor "dense_vector_drop"
  # Longer than the job that sent a request can run (`timeout/1`).
  @sent_s 5 * 60

  @impl VectorDrop
  def drop_spec,
    do: %{
      vector: QdrantLayout.float16(),
      cursor: @cursor,
      order: :dense_vector_drop,
      confirm: :dense_vector_drop_confirm,
      # The flags that say which dense vector is written and searched.
      watched: [:dense4_write, :dense4_read],
      label: "dense vector drop",
      what: "16-bit dense vectors"
    }

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(4)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    :ok = fit_segment_cap(DateTime.utc_now())
    VectorDrop.perform(__MODULE__)
  end

  @doc false
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    :ok = fit_segment_cap(Keyword.get_lazy(opts, :now, &DateTime.utc_now/0))
    VectorDrop.run(__MODULE__, opts)
  end

  # Not while a delete may be on its way: it needs the lowered cap.
  defp fit_segment_cap(now) do
    with false <- just_sent?(Cursor.get(@cursor), DateTime.to_unix(now)),
         {:error, reason} <- Qdrant.fit_segment_cap(Qdrant.collection_name()) do
      Logger.warning(
        "the segment cap was not checked or set, tried again at the next look",
        Metadata.with_category(:warning, :data, reason: Metadata.safe_reason(reason))
      )
    else
      _just_sent_or_ok -> :ok
    end
  end

  defp just_sent?(%{"state" => "called", "at" => at}, now), do: now - at < @sent_s
  defp just_sent?(_row, _now), do: false

  @impl VectorDrop
  def drop(confirm, opts) do
    VectorDrop.delete(confirm, opts, %{
      vector: QdrantLayout.float16(),
      in_use?: DenseVectors.float16_read?(),
      in_use: :dense_vector_in_use,
      quiet: {DenseVectors, :float16_unused}
    })
  end

  @impl VectorDrop
  def blocked(_now) do
    col = Qdrant.collection_name()

    cond do
      DenseVectors.float16_read?() -> :dense_vector_in_use
      not Map.get(DenseVectors.fill_state(col) || %{}, "on_disk", false) -> :not_on_disk
      true -> missing_blocked(Qdrant.count(col, DenseVectors.missing_filter()))
    end
  end

  defp missing_blocked({:ok, 0}), do: nil
  defp missing_blocked({:ok, _}), do: :points_without_4bit
  defp missing_blocked({:error, _}), do: :points_not_counted
end
