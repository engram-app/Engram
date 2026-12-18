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
    feed and never lost. `ReconcileKeywordIndex` walks each listed
    generation, with a cursor of its own.
  * `:kwsearch_read_gen` (1 or 2): the generation every search reads
    (`Tantivy.Client.search/4`). Switching reads and rolling back are this
    one value; kwsearch serves a generation only once it is loaded for its
    epoch, and answers `not_ready` (so the search falls back) before that.

  Rollout of a new generation: add it to `write_gens`, let the reconcile
  load and verify it (`/rebuilt`), switch `read_gen`, and drop the old one
  from `write_gens` once the new one has served long enough to keep.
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

  @doc """
  Whether generation `gen` is index vnext (gen 2 on): token changes (the
  script-only stemmer, `LangDetect.for_gen/2`) apply there and never to
  gen 1 or the sparse store, so a rollback to gen 1 reads today's index.
  """
  @spec vnext?(pos_integer()) :: boolean()
  def vnext?(gen), do: gen >= 2

  @spec read_gen() :: pos_integer()
  def read_gen, do: ServiceConfig.get(:kwsearch_read_gen, 1)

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
