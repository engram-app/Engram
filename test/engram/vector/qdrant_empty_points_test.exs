defmodule Engram.Vector.QdrantEmptyPointsTest do
  @moduledoc """
  The removal's filter against a real Qdrant (CI runs prod's version) under
  prod's limits, which refuse an unindexed filter on reads and on deletes:
  neither `has_vector` nor `has_id` needs an index, and the server checks both
  as it deletes. `Engram.FakeDenseStore` copies this behaviour.
  """
  # DataCase: a write of one vector reads the fill's row.
  use Engram.DataCase, async: false

  alias Engram.Indexing.EmptyPoints
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  @moduletag :qdrant_integration

  @dims 64

  setup do
    ServiceConfig.put_override(:qdrant_url, Engram.QdrantIntegration.url())
    ServiceConfig.put_override(:qdrant_keyword_probe, true)
    Engram.Cache.clear_local(:qdrant_keyword_vector)
    on_exit(fn -> Engram.Cache.clear_local(:qdrant_keyword_vector) end)

    col =
      "engram_empty_points_#{System.get_env("MIX_TEST_PARTITION")}_" <>
        Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    :ok = Qdrant.ensure_collection(col, @dims)
    Engram.QdrantIntegration.drop_on_exit(col)
    :ok = Engram.QdrantIntegration.prod_limits(col)
    :ok = Qdrant.add_turbo4_vector(col)
    %{col: col}
  end

  defp vector, do: for(_ <- 1..@dims, do: :rand.uniform() - 0.5)

  defp upsert(col, vectors) do
    id = Ecto.UUID.generate()
    :ok = Qdrant.upsert_points(col, [%{id: id, vector: vectors, payload: %{}}])
    id
  end

  test "it finds and deletes the points with no dense vector, and no other", %{col: col} do
    empty = for _ <- 1..3, do: upsert(col, %{})
    dense = upsert(col, %{"dense" => vector()})
    turbo = upsert(col, %{})
    :ok = Qdrant.update_vectors(col, [%{id: turbo, vector: %{"dense4_512" => vector()}}])

    {:ok, names} = Qdrant.dense_vectors_stored(col)
    assert names == ["dense", "dense4_512"]
    filter = EmptyPoints.filter(names)

    assert {:ok, 3} = Qdrant.count(col, filter)
    assert {:ok, 5} = Qdrant.count(col, %{})
    assert {:ok, %{points: points}} = Qdrant.scroll(col, filter: filter, limit: 256)
    assert Enum.sort(Enum.map(points, & &1["id"])) == Enum.sort(empty)

    # Asked to delete all of them but one, with the two that hold a vector: as
    # when a point gets its vector after the page was read.
    [spared | rest] = empty
    asked = [dense, turbo | rest]
    assert :ok = Qdrant.delete_matching(col, Map.put(filter, :must, [%{has_id: asked}]))

    assert {:ok, left} = Qdrant.retrieve(col, asked ++ [spared], with_vector: names)
    held = for %{qdrant_id: id, vector: [_ | _]} <- left, do: id
    assert Enum.sort(held) == Enum.sort([dense, turbo])
    assert Enum.sort(Enum.map(left, & &1.qdrant_id)) == Enum.sort([dense, turbo, spared])

    # CI prints no test names: this line in its log shows the test ran.
    IO.puts("empty points on Qdrant #{Qdrant.server_version()}: 2 deleted, 3 kept")
  end
end
