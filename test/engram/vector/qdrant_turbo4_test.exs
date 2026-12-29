defmodule Engram.Vector.QdrantTurbo4Test do
  @moduledoc """
  The move to 4-bit vectors against a real Qdrant (CI runs prod's version), the
  proof behind docs/context/qdrant-4bit-vectors.md and behind the behaviour
  `Engram.FakeDenseStore` copies: what `update_filter` skips, that an update
  never creates a point, that an upsert drops the vectors it does not name, and
  what is left after the 16-bit vector is deleted.
  """
  # DataCase: a write of one vector reads the fill's row.
  use Engram.DataCase, async: false

  alias Engram.ServiceConfig
  alias Engram.Vector.DenseVectors
  alias Engram.Vector.Qdrant

  @moduletag :qdrant_integration

  # More than the 4-bit vector keeps.
  @dims 768
  @user_id "11111111-1111-4111-8111-111111111111"
  @points 200
  @opts [user_id: @user_id, limit: 5]

  setup do
    ServiceConfig.put_override(:qdrant_url, Engram.QdrantIntegration.url())
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:qdrant_keyword_probe, true)
    Engram.Cache.clear_local(:qdrant_keyword_vector)
    on_exit(fn -> Engram.Cache.clear_local(:qdrant_keyword_vector) end)

    col =
      "engram_turbo4_#{System.get_env("MIX_TEST_PARTITION")}_" <>
        Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    :ok = Qdrant.ensure_collection(col, @dims)
    Engram.QdrantIntegration.drop_on_exit(col)

    # Prod's limits: without them a server takes calls that prod refuses.
    :ok = Engram.QdrantIntegration.prod_limits(col)

    points = for _ <- 1..@points, do: point()
    :ok = Qdrant.upsert_points(col, points)
    %{col: col, points: points}
  end

  defp vector, do: for(_ <- 1..@dims, do: :rand.uniform() - 0.5)

  defp point(id \\ Ecto.UUID.generate()),
    do: %{
      id: id,
      vector: %{"dense" => vector()},
      payload: %{"u" => Engram.Vector.FilterId.uuid(@user_id)}
    }

  defp stored(col, id) do
    {:ok, %{points: [%{"vector" => vector}]}} =
      Qdrant.scroll(col,
        filter: %{must: [%{has_id: [id]}]},
        # All it holds: naming one the collection lacks is a 400.
        with_vector: true,
        limit: 1
      )

    vector
  end

  defp missing(col) do
    {:ok, n} = Qdrant.count(col, DenseVectors.missing_filter())
    n
  end

  defp copies(points),
    do: for(p <- points, do: %{id: p.id, vector: DenseVectors.stored(p.vector, ["dense4_512"])})

  defp first_512(point), do: Enum.take(point.vector["dense"], 512)
  defp norm(v), do: :math.sqrt(Enum.sum(Enum.map(v, &(&1 * &1))))

  defp cosine(a, b) do
    dot = Enum.zip_with(a, b, &(&1 * &2)) |> Enum.sum()
    dot / (norm(a) * norm(b))
  end

  defp segment_cap(col) do
    {:ok, info} = Qdrant.collection_info(col)
    info["config"]["optimizer_config"]["max_segment_size"]
  end

  # The drop refuses a collection that is still optimizing.
  defp drop(col, name, tries \\ 100) do
    case Qdrant.drop_vector(col, name, Qdrant.server_version()) do
      {:error, {:not_settled, _, _}} when tries > 0 ->
        Process.sleep(100)
        drop(col, name, tries - 1)

      result ->
        result
    end
  end

  # Guards the guard: with the limits stored but not enforced, every other test
  # here would pass on a request that prod refuses.
  test "prod's limits are on: an add that asks for more time is refused", %{col: col} do
    assert {:ok, %{status: 400, body: %{"status" => %{"error" => error}}}} =
             Req.put("#{Engram.QdrantIntegration.url()}/collections/#{col}/vectors/dense4_512",
               params: [wait: true, timeout: 110],
               json: %{dense: %{size: @dims, distance: "Cosine", datatype: "turbo4"}},
               retry: false
             )

    assert error =~ ~s(for "timeout")
    assert {:ok, ["dense"]} = Qdrant.dense_vectors_stored(col)
  end

  test "add, on disk, fill, search, drop", %{col: col, points: points} do
    assert :ok = Qdrant.add_turbo4_vector(col)
    assert :ok = Qdrant.add_turbo4_vector(col)
    assert missing(col) == @points
    assert :ok = Qdrant.put_on_disk(col, "dense4_512")

    {:ok, info} = Qdrant.collection_info(col)

    assert %{"datatype" => "turbo4", "on_disk" => true, "size" => 512} =
             info["config"]["params"]["vectors"]["dense4_512"]

    for page <- Enum.chunk_every(points, 64),
        do: assert(:ok = Qdrant.update_vectors(col, copies(page), DenseVectors.lacks_turbo4()))

    assert missing(col) == 0

    [first | _] = points
    held = stored(col, first.id)
    assert length(held["dense"]) == @dims
    assert length(held["dense4_512"]) == 512
    assert cosine(held["dense4_512"], first_512(first)) > 0.95
    query = first.vector["dense"]

    # The server scales what it stores and what it is asked for to length 1, so
    # the cut needs no scaling of its own: the numbers sent are about 6.5 long.
    assert norm(first_512(first)) > 5
    assert_in_delta norm(held["dense4_512"]), 1, 0.2

    assert {:ok, [%{qdrant_id: id, score: score} | _]} =
             Qdrant.search(col, query, [using: "dense4_512"] ++ @opts)

    assert id == first.id
    assert_in_delta score, 1, 0.2

    assert :ok = Qdrant.fit_segment_cap(col)
    assert segment_cap(col) == nil
    assert :ok = drop(col, "dense")
    assert Map.keys(stored(col, first.id)) == ["dense4_512"]
    assert segment_cap(col) == 16_250

    # Another node, which has not read the collection since the drop, reads the
    # vector back to write it again.
    key = {Qdrant.base_url(), col}
    {:ok, {known, at}} = Engram.Cache.get(:qdrant_keyword_vector, key)
    stale = {%{known | dense: ["dense", "dense4_512"]}, at}
    :ok = Engram.Cache.put(:qdrant_keyword_vector, key, stale)

    assert {:ok, [%{vector: [_ | _] = back}]} =
             Qdrant.retrieve(col, [first.id], with_vector: true)

    assert cosine(back, first_512(first)) > 0.95

    # Written again as it was read: an unchanged chunk needs no new embedding.
    copy = %{point() | vector: %{"dense" => back}}
    assert :ok = Qdrant.upsert_points(col, [copy])
    assert cosine(stored(col, copy.id)["dense4_512"], first_512(first)) > 0.95
    assert :ok = Qdrant.delete_points(col, [copy.id])

    # From here writes and searches use what is left, whatever the flags say.
    new = point()
    assert :ok = Qdrant.upsert_points(col, [new])
    assert Map.keys(stored(col, new.id)) == ["dense4_512"]
    assert {:ok, [%{qdrant_id: ^id} | _]} = Qdrant.search(col, query, @opts)
    assert :ok = Qdrant.ensure_collection(col, @dims)

    # CI prints no test names: this line in its log shows the test ran.
    IO.puts("turbo4 move on Qdrant #{Qdrant.server_version()}: #{@points} points copied")
  end

  test "a copy skips a point that has a 4-bit vector, and creates none", ctx do
    %{col: col, points: [edited, deleted, plain | _]} = ctx
    :ok = Qdrant.add_turbo4_vector(col)

    ServiceConfig.put_override(:dense4_write, true)
    now = point(edited.id)
    :ok = Qdrant.upsert_points(col, [now])
    :ok = Qdrant.delete_points(col, [deleted.id])

    assert :ok =
             Qdrant.update_vectors(col, copies([edited, plain]), DenseVectors.lacks_turbo4())

    assert cosine(stored(col, edited.id)["dense4_512"], first_512(now)) > 0.95
    assert is_map_key(stored(col, plain.id), "dense4_512")

    assert {:error, {404, _}} =
             Qdrant.update_vectors(col, copies([deleted]), DenseVectors.lacks_turbo4())

    # Read by id, not counted with `has_id`: see the next test. `plain` shows
    # the read finds a point that is there.
    plain_id = plain.id
    assert {:ok, [%{qdrant_id: ^plain_id}]} = Qdrant.retrieve(col, [deleted.id, plain_id], [])
  end

  # Why the test above does not count its deleted point with `has_id` (upstream
  # issue 11056, fixed in 1.20.0). An older server skips a `must_not` that
  # equals the indexed `must` it reads the points by. While it rebuilds a
  # segment it answers `must: has_id A` there with `must_not: has_id <points
  # deleted since the rebuild began>` added, so when those are exactly A it
  # returns the deleted points until the rebuild ends. The delete itself is
  # kept, and a read by id or a vector search leaves such points out another
  # way. Both conditions sent by hand show it on a live point, no rebuild.
  test "before 1.20 a must_not equal to the has_id beside it is ignored", ctx do
    %{col: col, points: [%{id: a}, %{id: b} | _]} = ctx
    ignored = if Version.compare(Qdrant.server_version(), "1.20.0") == :lt, do: 1, else: 0

    assert {:ok, ^ignored} =
             Qdrant.count(col, %{must: [%{has_id: [a]}], must_not: [%{has_id: [a]}]})

    # Any other list is applied.
    assert {:ok, 0} =
             Qdrant.count(col, %{must: [%{has_id: [a]}], must_not: [%{has_id: [a, b]}]})
  end

  # Staging's, made by the release before this one.
  test "an older, uncut `dense4` stays apart, and can be deleted", ctx do
    %{col: col, points: [p | _]} = ctx

    assert {:ok, %{status: 200}} =
             Req.put("#{Engram.QdrantIntegration.url()}/collections/#{col}/vectors/dense4",
               params: [wait: true, timeout: 30],
               json: %{dense: %{size: @dims, distance: "Cosine", datatype: "turbo4"}},
               retry: false
             )

    old = %{id: p.id, vector: %{"dense4" => p.vector["dense"]}}
    assert :ok = Qdrant.update_vectors(col, [old])

    assert :ok = Qdrant.add_turbo4_vector(col)
    ServiceConfig.put_override(:dense4_write, true)
    new = point()
    assert :ok = Qdrant.upsert_points(col, [new])
    assert Enum.sort(Map.keys(stored(col, new.id))) == ["dense", "dense4_512"]

    assert :ok = drop(col, "dense4")
    assert Map.keys(stored(col, p.id)) == ["dense"]
    assert {:ok, ["dense", "dense4_512"]} = Qdrant.dense_vectors_stored(col)
  end

  # What `Engram.Workers.CheckDense4` asks.
  test "random points of one user, and a search that leaves one out", %{col: col, points: points} do
    other = put_in(point().payload["u"], Engram.Vector.FilterId.uuid(Ecto.UUID.generate()))
    empty = %{point() | vector: %{}}
    :ok = Qdrant.upsert_points(col, [other, empty])

    assert {:ok, picked} = Qdrant.random_points(col, @user_id, @points + 10, 3_000)
    assert Enum.sort(Enum.map(picked, & &1.qdrant_id)) == Enum.sort(Enum.map(points, & &1.id))
    assert Enum.all?(picked, &(length(&1.vector) == @dims))

    draws = for _ <- 1..20, {:ok, [p]} <- [Qdrant.random_points(col, @user_id, 1, 3_000)], do: p
    assert length(draws) == 20
    assert length(Enum.uniq_by(draws, & &1.qdrant_id)) > 5

    [%{qdrant_id: id, vector: query} | _] = picked
    assert {:ok, [%{qdrant_id: ^id} | _]} = Qdrant.search(col, query, @opts)

    for how <- [[], [exact: true]] do
      opts = [exclude_point_ids: [id]] ++ how ++ @opts
      assert {:ok, [_ | _] = hits} = Qdrant.search(col, query, opts)
      refute id in Enum.map(hits, & &1.qdrant_id)
    end
  end

  test "an upsert that names one vector drops the other", %{col: col, points: [p | _]} do
    :ok = Qdrant.add_turbo4_vector(col)
    :ok = Qdrant.update_vectors(col, copies([p]))
    :ok = Qdrant.upsert_points(col, [p])
    assert Map.keys(stored(col, p.id)) == ["dense"]
  end

  test "a new collection made with the 4-bit vector only is written and searched" do
    # Off suite-wide, and then the app never asks for the server's version and
    # creates the layout for an old one, which has no 4-bit vector.
    ServiceConfig.put_override(:qdrant_reconcile_config, true)
    ServiceConfig.put_override(:dense4_create, true)
    col = "engram_turbo4_new_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    assert :ok = Qdrant.ensure_collection(col, @dims)
    Engram.QdrantIntegration.drop_on_exit(col)

    p = point()
    assert :ok = Qdrant.upsert_points(col, [p])
    assert Map.keys(stored(col, p.id)) == ["dense4_512"]
    assert {:ok, [%{qdrant_id: id}]} = Qdrant.search(col, p.vector["dense"], @opts)
    assert id == p.id
  end
end
