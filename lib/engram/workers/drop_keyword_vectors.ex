defmodule Engram.Workers.DropKeywordVectors do
  @moduledoc """
  Deletes the stored keyword vectors (`KeywordStore.drop_sparse_vectors/2`)
  once, when the reviewed flags file orders it (`keyword_vector_drop` and
  `keyword_vector_drop_confirm`). NO UNDO. How it starts, waits, refuses and
  runs once: `Engram.Vector.VectorDrop`. Runbook:
  `docs/context/qdrant-keyword-vector-drop.md`.

  Its own checks: the sparse store is not in use, and the last kwsearch repair
  walk (and the one before it) repaired and skipped nothing, finished within 26
  hours, is not running, and checked the index kwsearch still serves.

  While the request runs, keyword searches read kwsearch and never this vector;
  meaning searches share the segments being changed and can be slower.
  """
  @behaviour Engram.Vector.VectorDrop

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.KeywordStore
  alias Engram.Vector.VectorDrop
  alias Engram.Workers.ReconcileKeywordIndex

  # The daily walk plus slack.
  @max_walk_age_s 26 * 3600

  @impl VectorDrop
  def drop_spec,
    do: %{
      vector: "keyword",
      cursor: "keyword_vector_drop",
      order: :keyword_vector_drop,
      confirm: :keyword_vector_drop_confirm,
      # The flags that say which keyword store is in use.
      watched: [:keyword_read, :keyword_sparse_write, :kwsearch_read_gen],
      label: "keyword vector drop",
      what: "keyword vectors"
    }

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(4)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: VectorDrop.perform(__MODULE__)

  @doc false
  @spec run(keyword()) :: :ok
  def run(opts \\ []), do: VectorDrop.run(__MODULE__, opts)

  @impl VectorDrop
  def drop(confirm, opts), do: KeywordStore.drop_sparse_vectors(confirm, opts)

  @impl VectorDrop
  def blocked(now) do
    if KeywordStore.sparse_written?(),
      do: :sparse_store_in_use,
      else: walk_blocked(ReconcileKeywordIndex.last_walk(), now)
  end

  defp walk_blocked(nil, _now), do: :no_finished_repair_walk

  defp walk_blocked(walk, now) do
    cond do
      DateTime.to_unix(now) - walk.done_at > @max_walk_age_s -> :repair_walk_too_old
      walk.repaired > 0 or walk.skipped > 0 -> :repair_walk_not_clean
      walk.repeats != 0 -> :repair_walk_before_not_clean
      true -> nil
    end
  end
end
