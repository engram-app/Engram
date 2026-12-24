defmodule Engram.Vector.QdrantKeywordVectorDropTest do
  @moduledoc """
  The keyword vector drop against a real Qdrant (CI runs prod's version), the
  proof behind docs/context/qdrant-keyword-vector-drop.md: what the server
  does with points that have no vector, with writes and searches after the
  drop, with the stored data on disk, and how the vector comes back.
  """
  use ExUnit.Case, async: false

  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  @moduletag :qdrant_integration

  @dims 8
  @user_id "11111111-1111-4111-8111-111111111111"
  @points 300
  @sparse %{indices: Enum.to_list(1..200), values: List.duplicate(1.0, 200)}
  @opts [user_id: @user_id, limit: 5]

  setup do
    ServiceConfig.put_override(:qdrant_url, qdrant_url())
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:qdrant_keyword_probe, true)
    Engram.Cache.clear_local(:qdrant_keyword_vector)
    on_exit(fn -> Engram.Cache.clear_local(:qdrant_keyword_vector) end)

    col =
      "engram_kwdrop_#{System.get_env("MIX_TEST_PARTITION")}_" <>
        Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    :ok = Qdrant.ensure_collection(col, @dims)
    Engram.QdrantIntegration.drop_on_exit(col)

    # The drop asks for 110 s, over prod's `max_timeout` of 30, and must pass.
    :ok = Engram.QdrantIntegration.prod_limits(col)

    dense = for _ <- 1..@points, do: point(%{"dense" => vector(), "keyword" => @sparse})
    bare = point(%{"keyword" => @sparse})

    for page <- Enum.chunk_every([bare | dense], Qdrant.max_write_batch()),
        do: :ok = Qdrant.upsert_points(col, page)

    %{col: col, bare: bare, dense: dense}
  end

  defp vector, do: for(_ <- 1..@dims, do: :rand.uniform())

  defp point(vector),
    do: %{
      id: Ecto.UUID.generate(),
      vector: vector,
      payload: %{"u" => Engram.Vector.FilterId.uuid(@user_id)}
    }

  # The drop refuses a collection that is still optimizing.
  defp drop(col, tries \\ 100) do
    case Qdrant.drop_keyword_vector(col) do
      {:error, {:not_settled, _, _}} when tries > 0 ->
        Process.sleep(100)
        drop(col, tries - 1)

      result ->
        result
    end
  end

  defp info(col) do
    {:ok, info} = Qdrant.collection_info(col)
    info
  end

  defp sparse_disk_bytes(col) do
    {:ok, report} = Qdrant.collection_memory(col)

    for v <- report["sparse_vectors"] || [],
        part <- ["storage", "index"],
        reduce: 0,
        do: (acc -> acc + (get_in(v, [part, "disk_bytes"]) || 0))
  end

  test "the drop frees the keyword data at once and keeps every point", ctx do
    %{col: col, bare: bare} = ctx
    assert Qdrant.probe_keyword_vector(col)
    assert {:ok, [_ | _]} = Qdrant.sparse_search(col, @sparse, @opts)
    before = sparse_disk_bytes(col)
    assert before > 0

    assert :ok = drop(col)

    refute Qdrant.keyword_vector?(col)
    assert sparse_disk_bytes(col) == 0

    # CI prints no test names: this line in its log shows the test ran.
    IO.puts(
      "keyword vector drop on Qdrant #{Qdrant.server_version()}: #{before} -> 0 sparse bytes on disk"
    )

    assert (info(col)["config"]["params"]["sparse_vectors"] || %{}) == %{}

    # No point goes, not even one whose only vector was the dropped one
    # (OrphanSweep would re-index its note).
    assert {:ok, %{points: points}} =
             Qdrant.scroll(col, filter: %{}, with_payload: true, limit: 1000)

    assert length(points) == @points + 1
    assert Enum.any?(points, &(&1["id"] == bare.id and map_size(&1["payload"]) == 1))

    assert {:ok, [_ | _]} = Qdrant.search(col, vector(), @opts)

    # Dropping again is a no-op, and boot accepts the collection.
    assert :ok = Qdrant.drop_keyword_vector(col)
    assert :ok = Qdrant.ensure_collection(col, @dims)
  end

  test "after the drop: dense and vector-less points are written, a keyword vector is refused",
       %{col: col} do
    :ok = drop(col)

    empty = point(%{})
    assert :ok = Qdrant.upsert_points(col, [empty, point(%{"dense" => vector()})])

    assert {:ok, %{points: [%{"id" => id}]}} =
             Qdrant.scroll(col, filter: %{must: [%{has_id: [empty.id]}]}, limit: 5)

    assert id == empty.id

    # What a node still on the old flag would get: an error, never a silent loss.
    assert {:error, _} = Qdrant.upsert_points(col, [point(%{"keyword" => @sparse})])
    assert {:error, _} = Qdrant.sparse_search(col, @sparse, @opts)
  end

  test "points written while the drop runs are all kept", %{col: col} do
    test_pid = self()

    writers =
      for _ <- 1..4 do
        Task.async(fn ->
          for i <- 1..40 do
            if i == 5, do: send(test_pid, :writing)
            p = point(%{"dense" => vector()})
            :ok = Qdrant.upsert_points(col, [p])
            p.id
          end
        end)
      end

    for _ <- writers, do: assert_receive(:writing, 10_000)
    assert :ok = drop(col)
    ids = Enum.flat_map(writers, &Task.await(&1, 30_000))

    assert {:ok, %{points: found}} =
             Qdrant.scroll(col, filter: %{must: [%{has_id: ids}]}, limit: 1000)

    assert length(found) == length(ids)
    assert {:ok, [_ | _]} = Qdrant.search(col, vector(), @opts)
  end

  test "a vector-less point is accepted while the keyword vector exists (writes stopped, no drop)",
       %{col: col} do
    empty = point(%{})
    assert :ok = Qdrant.upsert_points(col, [empty])

    # And a later refresh can put its keyword vector back in place.
    assert :ok = Qdrant.update_vectors(col, [%{id: empty.id, vector: %{"keyword" => @sparse}}])
  end

  test "the way back: the vector is created again empty, then filled in place", ctx do
    %{col: col, dense: [first | _]} = ctx
    :ok = drop(col)

    # The documented request (the runbook's "Undo").
    assert {:ok, %{status: 200}} =
             Req.put("#{qdrant_url()}/collections/#{col}/vectors/keyword?wait=true",
               json: %{sparse: %{modifier: "idf"}}
             )

    assert Qdrant.probe_keyword_vector(col)
    assert {:ok, []} = Qdrant.sparse_search(col, @sparse, @opts)

    assert :ok = Qdrant.update_vectors(col, [%{id: first.id, vector: %{"keyword" => @sparse}}])
    assert {:ok, [%{qdrant_id: id}]} = Qdrant.sparse_search(col, @sparse, @opts)
    assert id == first.id
  end

  defp qdrant_url do
    System.get_env("QDRANT_URL") ||
      Application.get_env(:engram, :qdrant_url, "http://localhost:6333")
  end
end
