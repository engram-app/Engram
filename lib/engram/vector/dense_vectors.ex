defmodule Engram.Vector.DenseVectors do
  @moduledoc """
  Which stored form of the dense vector is written and which is searched, while
  a collection moves from 16-bit (`dense`) to 4-bit (`dense4_512`) vectors.
  Runbook: `docs/context/qdrant-4bit-vectors.md`. Every flag is off by default,
  and then nothing here differs from a collection that only ever had `dense`.

    * `dense4_write`: every point write carries both (`write_names/1`).
    * `dense4_read`: searches read `dense4_512` (`read_name/1`), and only
      while the fill has verified that no point lacks it.

  The 4-bit vector holds the first 512 numbers of the 16-bit one. Everything
  sent under a name, stored or searched, goes through `fit/2`.

  What the collection HAS decides first, the flags second
  (`Qdrant.dense_vectors/2`): Qdrant answers 400 to a write or search naming a
  vector that is not there. So once `dense` is dropped, no flag can point
  anything at it.

  ## Why a point can lack `dense4_512`

  An upsert replaces the whole point, so one written without it loses it.
  That happens only on a node whose `dense4_write` is off. Such a write first
  starts the fill over (`restart_fill/1`): searches return to `dense` before
  they could miss the point, and the copy waits its 10 minutes again. A node
  that has not loaded its flags yet writes both when the collection has both.
  """

  alias Engram.Cache
  alias Engram.Maintenance.Cursor
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Vector.Qdrant
  alias Engram.Vector.QdrantLayout
  alias Engram.Vector.VectorDrop

  @float16 QdrantLayout.float16()
  @turbo4 QdrantLayout.turbo4()
  @flags [:dense4_add, :dense4_write, :dense4_fill, :dense4_read]
  # `Engram.Workers.FillDense4`'s row, which says whether the copy is complete.
  # Named after the vector: an older release's row is about another one.
  @cursor "#{@turbo4}_fill"

  @doc "The name of the fill's `Engram.Maintenance.Cursor` row."
  def cursor, do: @cursor

  @doc """
  The names a point's dense vector is stored under. An error while the
  collection was never read and the 4-bit writes are on, or may be (this node's
  flags have not loaded): guessing would leave a point without its 4-bit vector
  and nobody would know.
  """
  @spec write_names(String.t()) :: {:ok, [String.t()]} | {:error, :collection_unreadable}
  def write_names(col) do
    case names(col) do
      [@turbo4] ->
        {:ok, [@turbo4]}

      [@float16, @turbo4] = both ->
        if flag?(:dense4_write) or not Flags.settled?() do
          {:ok, both}
        else
          :ok = restart_fill(col)
          {:ok, [@float16]}
        end

      nil ->
        if probed?() and (flag?(:dense4_write) or not Flags.settled?()),
          do: {:error, :collection_unreadable},
          else: {:ok, [@float16]}

      _float16 ->
        {:ok, [@float16]}
    end
  end

  @doc "`vector` as a caller built it, its dense vector under each of `names`, cut to fit."
  @spec stored(map(), [String.t()]) :: map()
  def stored(%{@float16 => dense} = vector, names),
    do: vector |> Map.delete(@float16) |> Map.merge(Map.new(names, &{&1, fit(dense, &1)}))

  def stored(vector, _names), do: vector

  @doc """
  `vector` (a list, or packed float32) as the vector called `name` takes it: the
  4-bit one takes the first `QdrantLayout.turbo4_dims/1` numbers. A shorter one
  stays as it is. Not scaled back to length 1: Qdrant does that itself for a
  cosine vector, on every write and to every query.
  """
  @spec fit([number()] | binary(), String.t()) :: [number()] | binary()
  def fit(vector, @turbo4) when is_binary(vector),
    do: binary_part(vector, 0, 4 * QdrantLayout.turbo4_dims(div(byte_size(vector), 4)))

  def fit(vector, @turbo4), do: Enum.take(vector, QdrantLayout.turbo4_dims(length(vector)))
  def fit(vector, _name), do: vector

  @doc "The dense vector searches read."
  @spec read_name(String.t()) :: String.t()
  def read_name(col) do
    case names(col) do
      [@turbo4] ->
        @turbo4

      [@float16, @turbo4] ->
        if flag?(:dense4_read) and filled?(col),
          do: @turbo4,
          else: @float16

      _ ->
        @float16
    end
  end

  @doc """
  Whether both vectors can be searched and compared
  (`Engram.Search.Dense4Shadow`): the collection has both, and the 4-bit one
  is as complete as `dense4_read` needs it.
  """
  @spec comparable?(String.t()) :: boolean()
  def comparable?(col), do: names(col) == [@float16, @turbo4] and filled?(col)

  @doc """
  The names to ask for when stored vectors are read back to be written again.
  All there are: a name dropped a moment ago must not read as "no vector",
  which would be paid for with a new embedding. The server refuses a request
  that names it, and `Qdrant.retrieve/3` asks again without it.
  """
  @spec copy_names(String.t()) :: [String.t()]
  def copy_names(col) do
    case names(col) do
      nil -> [@float16]
      names -> names
    end
  end

  @doc "The dense vector of a point as Qdrant returned it, the most exact one it holds."
  @spec of_point(map()) :: [number()] | nil
  def of_point(%{"vector" => %{} = named}), do: named[@float16] || named[@turbo4]
  def of_point(_point), do: nil

  # No specs on these two constants: dialyzer calls `map()` a supertype.
  @doc "The points the fill still has to copy, as a filter."
  def missing_filter,
    do: %{must: [%{has_vector: @float16}], must_not: [%{has_vector: @turbo4}]}

  @doc "Matches the points without a 4-bit vector (`Qdrant.update_vectors/3`'s `only`)."
  def lacks_turbo4, do: %{must_not: [%{has_vector: @turbo4}]}

  @doc """
  1 while this node writes both vectors and has its real flag values, else 0:
  what the fill asks every node before it copies. An older release answers its
  own `dual_writes/0` about another 4-bit vector, hence the new name.
  """
  @spec dual_writes_512() :: 0 | 1
  def dual_writes_512 do
    both? = names(Qdrant.collection_name()) == [@float16, @turbo4]
    if both? and flag?(:dense4_write) and Flags.settled?(), do: 1, else: 0
  end

  @doc """
  1 when this node searches the 4-bit vector and has been up for 10 minutes,
  else 0: what the drop of the 16-bit one asks every node.
  """
  @spec float16_unused() :: 0 | 1
  def float16_unused, do: VectorDrop.quiet(not float16_read?())

  @doc "Whether searches on this node read the 16-bit vector."
  @spec float16_read?() :: boolean()
  def float16_read?, do: read_name(Qdrant.collection_name()) == @float16

  @doc "The fill's row for `col`, or nil when it never ran on it."
  @spec fill_state(String.t()) :: map() | nil
  def fill_state(col) do
    case Cursor.get(@cursor) do
      %{"collection" => ^col} = row -> row
      _ -> nil
    end
  end

  @doc "Moves the fill's row from `old` to `new`, and has every node read it again."
  @spec move_fill(String.t(), map(), map()) :: boolean()
  def move_fill(col, old, new) do
    moved? = Cursor.swap(@cursor, old, new)
    :ok = Cache.evict(:dense4_verified, col)
    moved?
  end

  @doc "The fill's `row` with its wait and its walk started over, nothing verified."
  @spec restarted(map()) :: map()
  def restarted(row),
    do: Map.merge(row, %{"state" => "filling", "offset" => nil, "dual_at" => nil})

  @doc """
  Forgets the fill's row, before the 4-bit vector is added: a row from an
  earlier one (the collection was made again, or restored from an older backup)
  would call the new, empty vector verified and on disk.
  """
  @spec forget_fill(String.t()) :: :ok
  def forget_fill(col) do
    :ok = Cursor.reset(@cursor)
    Cache.evict(:dense4_verified, col)
  end

  @doc "`oversampling` of a search on the 4-bit vector (its flag, default 4)."
  @spec oversampling() :: float()
  def oversampling, do: ServiceConfig.get(:dense4_oversampling, 4) / 1

  @doc "`hnsw_ef` of a search on the 4-bit vector (its flag, default 512)."
  @spec hnsw_ef() :: pos_integer()
  def hnsw_ef, do: ServiceConfig.get(:dense4_hnsw_ef, 512)

  # Read from the server again each minute only while a step is under way:
  # with every flag off nothing changes which vectors there are.
  defp names(col), do: Qdrant.dense_vectors(col, Enum.any?(@flags, &flag?/1))

  defp flag?(key), do: ServiceConfig.get(key, false) == true
  defp probed?, do: ServiceConfig.get(:qdrant_keyword_probe, true)

  # Every point has a 4-bit vector, and keeps it on the next write.
  defp filled?(col), do: flag?(:dense4_write) and verified?(col)

  defp verified?(col) do
    Cache.fetch(:dense4_verified, col, fn ->
      match?(%{"state" => "verified"}, fill_state(col))
    end)
  end

  # From the row itself, not the cache: a node that cached "no" a moment before
  # the fill finished must still take it back. A started wait goes too: it
  # promises that no node writes one vector, and the fill does not see a flag
  # that went off and on between two looks. Tried again when the row moved
  # meanwhile: the fill may just have verified it.
  defp restart_fill(col) do
    row = fill_state(col)

    if row != nil and (row["state"] == "verified" or row["dual_at"] != nil) and
         not move_fill(col, row, restarted(row)),
       do: restart_fill(col),
       else: :ok
  end
end
