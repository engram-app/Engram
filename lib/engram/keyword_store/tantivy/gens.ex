defmodule Engram.KeywordStore.Tantivy.Gens do
  @moduledoc """
  Which kwsearch index generations the app writes and reads: the one place
  both settings are read.

  A new index format builds as a new generation beside the served one, in
  the same kwsearch process (`native/kwsearch`, `feed::Shards`): the old one
  keeps answering searches and keeps applying the feed while the new one
  loads, so a reindex has no not-ready window.

  * `:kwsearch_write_gens` (`"1"`, `"1,2"` or `"2"`): `Tantivy.Feed`
    writes one `keyword_feed` row per listed generation for every op, in the
    chunk-row transaction, so a write made while a generation loads is in its
    feed. Rows Postgres refuses for a generation beside the first never fail
    the write; that generation reloads (`Tantivy.Feed`, "beside the first
    one"). `ReconcileKeywordIndex` walks each listed
    generation, with a cursor of its own.
  * `:kwsearch_read_gen` (1 or 2): the generation every search reads
    (`Tantivy.Client.search/4`). Switching reads and rolling back are this
    one value; kwsearch serves a generation only once it is loaded for its
    epoch, and answers `not_ready` (so the search falls back) before that.

  Rollout of a new generation: add it to `write_gens`, let the reconcile
  load and verify it (`/rebuilt`), switch `read_gen`, and drop the old one
  from `write_gens` once the new one has served long enough to keep.

  Rollback is `read_gen` alone only while the old generation is still in
  `write_gens`. Once dropped it is never read (`search_gen/0`): it missed
  every write since. To bring it back, restart kwsearch without it in
  `KW_GENERATIONS`, then with it: a generation reopened after a run that did
  not hold it reloads as a new epoch (`feed::Index::open`), then add it back
  to `write_gens` and let the reconcile load it before reads move.
  """

  alias Engram.ServiceConfig

  @doc "The setting's allowed values (`ServiceConfig.Overrides`)."
  def write_gens_values, do: ~w(1 1,2 2)

  @spec write_gens() :: [pos_integer()]
  def write_gens do
    :kwsearch_write_gens
    |> ServiceConfig.get("1")
    |> to_string()
    |> String.split(",", trim: true)
    |> Enum.map(&String.to_integer(String.trim(&1)))
  end

  # kwfeed `V2_FROM_GEN`: the first generation whose rows and requests are v2.
  @v2_from_gen 2

  @doc """
  Whether generation `gen` is index vnext (kwfeed v2, gen 2 on): v2 rows
  and requests with word pairs (`Ranking`), and the vnext token changes
  (`LangDetect.detect_gens/1`: script stems). None of it
  reaches gen 1 or the sparse store, so a rollback to gen 1 reads today's
  index. The one place that says which generations are vnext.
  """
  @spec v2?(integer()) :: boolean()
  def v2?(gen), do: gen >= @v2_from_gen

  @spec read_gen() :: pos_integer()
  def read_gen, do: ServiceConfig.get(:kwsearch_read_gen, 1)

  @doc """
  The generation a search may read: `read_gen/0`, only while it is also
  written. A generation dropped from `write_gens` gets no feed row and no
  reconcile walk, yet kwsearch still holds it under its finished epoch, so
  reading it (a rollback by `read_gen` alone after the old generation was
  dropped) would serve an index missing every write and delete since. The
  search falls back instead.
  """
  @spec search_gen() :: {:ok, pos_integer()} | {:error, :kwsearch_gen_not_written}
  def search_gen do
    gen = read_gen()
    if gen in write_gens(), do: {:ok, gen}, else: {:error, :kwsearch_gen_not_written}
  end

  @doc """
  The generations the reconcile walks, the read generation first: it is the
  one searches depend on, so its repairs never wait behind another's load.
  """
  @spec walk_order() :: [pos_integer()]
  def walk_order do
    gens = write_gens()
    read = read_gen()
    if read in gens, do: [read | List.delete(gens, read)], else: gens
  end
end
