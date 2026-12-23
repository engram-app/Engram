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
  """
  @behaviour Engram.Vector.VectorDrop

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Vector.DenseVectors
  alias Engram.Vector.Qdrant
  alias Engram.Vector.QdrantLayout
  alias Engram.Vector.VectorDrop

  @impl VectorDrop
  def drop_spec,
    do: %{
      vector: QdrantLayout.float16(),
      cursor: "dense_vector_drop",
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
  def perform(%Oban.Job{}), do: VectorDrop.perform(__MODULE__)

  @doc false
  @spec run(keyword()) :: :ok
  def run(opts \\ []), do: VectorDrop.run(__MODULE__, opts)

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
