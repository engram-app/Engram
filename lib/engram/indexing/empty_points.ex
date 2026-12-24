defmodule Engram.Indexing.EmptyPoints do
  @moduledoc """
  Points that hold no vector: those of keyword-only chunks (frontmatter, data,
  drawings, a note's typed edits until its dense pass, a floor index). Once the
  keyword vectors are out of Qdrant (`docs/context/qdrant-keyword-vector-drop.md`)
  such a point answers no search and still takes a full dense slot. Two
  flags-only switches, both default off (`docs/context/qdrant-empty-points.md`):

    * `empty_point_skip`: index passes stop writing them (`skip?/0`).
    * `empty_point_purge`: `Engram.Workers.PurgeEmptyPoints` counts, then
      deletes, those already stored.

  A row whose point is left out says so (`chunk_points.no_point`). Nothing else
  could tell it from a row whose point was lost: the row does not hold the
  chunk's kind, and its fingerprint is keyed. So `Engram.Workers.OrphanSweep`
  repairs a lost point as before and leaves a marked row alone.
  """

  alias Engram.KeywordStore
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Vector.Qdrant

  @doc """
  Whether an index pass leaves a keyword-only chunk's point out. The flag is
  IGNORED while the sparse store is read or written (self-host keeps its
  keywords in those points), and until the collection's `keyword` vector is
  gone: undoing the stop of its writes puts it back on every point, and fails
  on a missing one.
  """
  @spec skip?() :: boolean()
  def skip? do
    ServiceConfig.get(:empty_point_skip, false) == true and
      not KeywordStore.sparse_written?() and not Qdrant.keyword_vector?()
  end

  @doc """
  1 while this node leaves the points out and has its real flag values, else 0:
  what the removal asks every node.
  """
  @spec skipping() :: 0 | 1
  def skipping, do: if(skip?() and Flags.settled?(), do: 1, else: 0)

  @doc """
  Matches the points holding none of `dense`, the collection's dense vectors
  as just read from the server. Never of an empty list: that is every point.
  """
  @spec filter([String.t(), ...]) :: %{must_not: [%{has_vector: String.t()}, ...]}
  def filter([_ | _] = dense), do: %{must_not: Enum.map(dense, &%{has_vector: &1})}
end
