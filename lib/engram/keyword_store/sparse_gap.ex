defmodule Engram.KeywordStore.SparseGap do
  @moduledoc """
  Which notes the sparse store misses because their keyword write was skipped
  (`KeywordStore.sparse_written?/0` false), so that turning the writes back on
  heals exactly those.

  The sign of `notes.keyword_version` says it: `4` is encoding 4 in both
  stores, `-4` is encoding 4 in the kwsearch feed only. NULL and an older
  version keep their meaning (behind in both).

    * Writes stopped: `-4` is current. The keyword sweep still runs, because
      it also keeps the feed right (a DEK rotation, a keyword bump), and it
      does not pick a refreshed note again.
    * Writes on: `-4` is below every target, so the sweep refreshes the note.
      No Voyage call. A release that does not know the sign reads it so too.

  `IndexVersions` is closed by then, so nothing would sweep: the first
  skipped write leaves a marker row, and the first `ReconcileEmbeddings` run
  that finds it with the writes back on asks for a fleet version check.
  """

  import Ecto.Query

  alias Engram.Cache
  alias Engram.KeywordStore
  alias Engram.Maintenance.Cursor
  alias Engram.Workers.ReconcileEmbeddings

  @marker "keyword:sparse_gap"

  @doc "The stamp for a note just encoded at `version`; `written?`: in the sparse store too."
  @spec stamp(pos_integer(), boolean()) :: integer()
  def stamp(version, true), do: version

  def stamp(version, false) do
    # One read per node and TTL (30 s), not one per note. A node whose flag
    # lags behind a heal marks again, and the next run heals its notes too.
    _ = Cache.fetch(:rebuild, :sparse_gap_marked, &mark/0)
    -version
  end

  defp mark do
    if Cursor.get(@marker) == nil,
      do: :ok = Cursor.put(@marker, %{"id" => Ecto.UUID.generate()})

    true
  end

  @doc "Notes whose keyword vectors are behind `version` in a store that is written now."
  @spec stale_dynamic(pos_integer()) :: Ecto.Query.dynamic_expr()
  def stale_dynamic(version) do
    if KeywordStore.sparse_written?(),
      do: dynamic([n], is_nil(n.keyword_version) or n.keyword_version < ^version),
      else:
        dynamic(
          [n],
          is_nil(n.keyword_version) or fragment("abs(?)", n.keyword_version) < ^version
        )
  end

  @doc """
  Asks for the version check once the writes are back on after a gap. Marker
  last: a crash in between only asks twice.
  """
  @spec heal() :: :ok
  def heal do
    marker = Cursor.get(@marker)

    if marker != nil and KeywordStore.sparse_written?() do
      {:ok, _job} = ReconcileEmbeddings.version_check()
      _ = Cursor.reset_if(@marker, marker)
    end

    :ok
  end
end
