defmodule Engram.Workers.FillDense4Test do
  @moduledoc """
  The copy of the 16-bit vectors into the 4-bit ones: nothing stale, nothing
  missing, nothing brought back. async: false: the caches are node-wide.
  """
  use Engram.DataCase, async: false

  import Engram.ServiceFlagsHelpers
  import ExUnit.CaptureLog

  alias Engram.FakeDenseStore, as: Store
  alias Engram.Maintenance.Cursor
  alias Engram.ServiceConfig
  alias Engram.Vector.DenseVectors
  alias Engram.Vector.Qdrant
  alias Engram.Workers.FillDense4

  @col "engram_notes"
  @caches [:qdrant_keyword_vector, :dense4_verified, :rebuild, :qdrant_pressure, :qdrant_version]
  @old [1.0, 0.0, 0.0, 0.0]
  @new [0.0, 1.0, 0.0, 0.0]
  @peer :"engram@10.0.0.9"

  setup do
    clear()
    on_exit(&clear/0)
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    ServiceConfig.put_override(:dense4_fill_points_per_s, 5_000)
    :ok
  end

  defp clear, do: Enum.each(@caches, &Engram.Cache.clear_local/1)
  defp on(flags), do: Enum.each(flags, &ServiceConfig.put_override(&1, true))
  defp off(flag), do: ServiceConfig.put_override(flag, false)
  defp id(n), do: n |> Integer.to_string() |> String.pad_leading(4, "0")
  defp old_points(n), do: Map.new(1..n//1, &{id(&1), %{"dense" => @old}})
  defp both(vector), do: %{"dense" => vector, "dense4_512" => vector}

  defp store(n, state \\ %{}),
    do: Store.start(Map.merge(%{vectors: ["dense", "dense4_512"], points: old_points(n)}, state))

  defp copying, do: on([:dense4_write, :dense4_fill])
  defp state, do: Cursor.get("dense4_512_fill")["state"]

  # The vector is on disk, and every node has written both for 10 minutes.
  defp waited do
    now = System.system_time(:second)
    assert {:snooze, 60} = FillDense4.run(now: now)
    if Cursor.get("dense4_512_fill")["dual_at"] == nil, do: FillDense4.run(now: now)
    now + 600
  end

  defp upsert(id, vector),
    do: Qdrant.upsert_points(@col, [%{id: id, vector: %{"dense" => vector}, payload: %{}}])

  defp requests(acc \\ []) do
    receive do
      {:store, method, path, body} -> requests([{method, path, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "every flag off (the default)" do
    test "the job sends no request and stores no row" do
      store(3)
      assert :ok = FillDense4.run()
      assert requests() == []
      assert Cursor.get("dense4_512_fill") == nil
    end

    test "a write stores and a search reads the 16-bit vector only, with today's params" do
      store = store(0, %{vectors: ["dense"]})
      assert :ok = upsert("a", @new)
      assert Store.points(store) == %{"a" => %{"dense" => @new}}

      assert {:ok, []} = Qdrant.search(@col, @new, user_id: Ecto.UUID.generate(), limit: 5)
      assert {_, _, body} = List.last(requests())
      assert body["using"] == "dense"
      refute get_in(body, ["params", "hnsw_ef"])
    end
  end

  # A collection that has both vectors: with one only, a write or search could
  # not name the other whatever the flags said.
  test "with every flag off a collection that has both is written and read as 16-bit" do
    store = store(0)
    assert :ok = upsert("a", @new)
    assert Store.points(store) == %{"a" => %{"dense" => @new}}
    assert {:ok, []} = Qdrant.search(@col, @new, user_id: Ecto.UUID.generate(), limit: 5)
    assert {_, _, %{"using" => "dense"}} = List.last(requests())
  end

  describe "adding the vector" do
    test "forgets a row that verified an earlier one" do
      store = store(3)
      on([:dense4_read])
      copying()
      assert :ok = FillDense4.run(now: waited())
      assert DenseVectors.read_name(@col) == "dense4_512"

      # The collection comes back from a backup made before the add.
      clear()
      Store.set(store, %{vectors: ["dense"], points: old_points(3), on_disk: false})
      off(:dense4_fill)
      on([:dense4_add])
      assert :ok = FillDense4.run()
      assert Store.get(store).vectors == ["dense", "dense4_512"]
      assert DenseVectors.read_name(@col) == "dense"

      on([:dense4_fill])
      now = waited()
      assert Store.get(store).on_disk
      assert :ok = FillDense4.run(now: now)
      assert DenseVectors.read_name(@col) == "dense4_512"
    end

    test "adds it once, as turbo4 with the 16-bit one's shape" do
      store = store(1, %{vectors: ["dense"]})
      on([:dense4_add])
      assert :ok = FillDense4.run()
      assert :ok = FillDense4.run()

      assert [body] =
               for(
                 {"PUT", "/collections/engram_notes/vectors/dense4_512", b} <- requests(),
                 do: b
               )

      assert body == %{
               "dense" => %{"size" => 4, "distance" => "Cosine", "datatype" => "turbo4"}
             }

      assert Store.get(store).vectors == ["dense", "dense4_512"]
    end

    test "is refused without disk headroom and on an older server" do
      on([:dense4_add])

      for bad <- [%{used: 78}, %{version: "1.18.3"}] do
        clear()
        store = store(1, Map.put(bad, :vectors, ["dense"]))
        assert capture_log(fn -> assert :ok = FillDense4.run() end) =~ "was not added"
        assert Store.get(store).vectors == ["dense"]
      end
    end
  end

  test "copies nothing until the empty vector is on disk" do
    store = store(3, %{used: 78})
    copying()
    now = System.system_time(:second)
    log = capture_log(fn -> assert :ok = FillDense4.run(now: now) end)
    assert log =~ "not moved on disk"
    refute Store.get(store).on_disk

    Store.set(store, %{used: 10})
    assert {:snooze, 60} = FillDense4.run(now: now)
    assert Store.get(store).on_disk
    assert Store.points(store) == old_points(3)
  end

  test "copies every point and verifies 0 missing" do
    store = store(150)
    copying()
    now = waited()

    log = capture_log(fn -> assert :ok = FillDense4.run(now: now) end)
    assert log =~ "points missing the 4-bit vector = 0"
    assert Enum.all?(Store.points(store), fn {_, v} -> v == both(@old) end)

    assert %{"state" => "verified", "on_disk" => true, "copied" => 150} =
             Cursor.get("dense4_512_fill")
  end

  test "waits 10 minutes from the moment every node writes both" do
    store = store(3)
    copying()
    now = waited()
    assert {:snooze, _} = FillDense4.run(now: now - 1)

    behind = [peers: fn -> [@peer] end, multicall: fn [@peer] -> [{:ok, 0}] end]
    assert {:snooze, 60} = FillDense4.run([now: now] ++ behind)
    assert Cursor.get("dense4_512_fill")["dual_at"] == nil
    # The wait is over again, from the start.
    assert {:snooze, 60} = FillDense4.run(now: now)
    assert {:snooze, 60} = FillDense4.run(now: now + 599)
    assert Store.points(store) == old_points(3)
    assert :ok = FillDense4.run(now: now + 600)
  end

  test "waits again when nobody ran the fill for 10 minutes" do
    store = store(3)
    copying()
    now = waited()
    # The fill was off for a day: who wrote what meanwhile, nobody asked.
    later = now + 86_400
    assert {:snooze, 60} = FillDense4.run(now: later)
    assert Store.points(store) == old_points(3)
    assert {:snooze, 60} = FillDense4.run(now: later + 300)
    assert :ok = FillDense4.run(now: later + 600)
    assert state() == "verified"
  end

  test "a write of one vector between two looks starts the wait over" do
    store = store(3)
    copying()
    now = waited()
    off(:dense4_write)
    assert :ok = upsert(id(1), @new)
    on([:dense4_write])

    assert {:snooze, 60} = FillDense4.run(now: now)
    assert Store.points(store)[id(2)] == %{"dense" => @old}
    assert {:snooze, 60} = FillDense4.run(now: now + 599)
    assert :ok = FillDense4.run(now: now + 600)
    assert Store.points(store)[id(1)] == both(@new)
  end

  test "stands still while Qdrant's memory is near the limit for user writes" do
    ServiceConfig.put_override(:qdrant_memory_limit_bytes, 1_000_000_000)
    store = store(3, %{resident: 800_000_000})
    copying()
    now = waited()
    assert {:snooze, 60} = FillDense4.run(now: now)
    assert Store.points(store) == old_points(3)

    Store.set(store, %{resident: 100_000_000})
    clear()
    assert :ok = FillDense4.run(now: now)
    assert state() == "verified"
  end

  test "does not copy while this node writes one vector" do
    store = store(3)
    on([:dense4_fill])
    now = waited()
    assert {:snooze, 60} = FillDense4.run(now: now)
    assert Store.points(store) == old_points(3)
  end

  test "an edit between the read of a page and its write keeps the new vector" do
    store = store(3)
    copying()
    now = waited()
    Store.set(store, %{after_read: &Store.put_point(&1, id(2), both(@new))})

    assert :ok = FillDense4.run(now: now)
    assert Store.points(store)[id(2)] == both(@new)
    assert Store.points(store)[id(3)] == both(@old)
    assert state() == "verified"
  end

  test "a delete between the read of a page and its write stays a delete" do
    store = store(3)
    copying()
    now = waited()
    Store.set(store, %{after_read: &Store.delete_point(&1, id(2))})

    assert :ok = FillDense4.run(now: now)
    assert Store.points(store) == %{id(1) => both(@old), id(3) => both(@old)}
    assert state() == "verified"
  end

  test "a hop out of time resumes at its place" do
    store = store(150)
    copying()
    now = waited()

    assert {:snooze, 1} = FillDense4.run(now: now, hop_ms: -1)
    assert %{"offset" => "0065", "copied" => 64} = Cursor.get("dense4_512_fill")
    requests()
    assert :ok = FillDense4.run(now: now)
    assert Enum.all?(Store.points(store), fn {_, v} -> v == both(@old) end)

    assert ["0065" | _] =
             for({_, "/collections/engram_notes/points/scroll", b} <- requests(), do: b["offset"])
  end

  test "a crash after a page was written, before its place was stored, loses nothing" do
    store = store(150)
    copying()
    now = waited()
    row = Cursor.get("dense4_512_fill")
    assert {:snooze, 1} = FillDense4.run(now: now, hop_ms: -1)
    Cursor.put("dense4_512_fill", row)
    # An edit after the copy, before the walk comes by again.
    assert :ok = upsert(id(1), @new)
    requests()

    assert :ok = FillDense4.run(now: now)

    # The page written before the crash is not sent a second time.
    sent =
      for {"PUT", "/collections/engram_notes/points/vectors", b} <- requests(),
          p <- b["points"],
          do: p["id"]

    assert sent == Enum.map(65..150, &id/1)
    assert Store.points(store)[id(1)] == both(@new)
    assert Enum.all?(Store.points(store), fn {_, v} -> is_map_key(v, "dense4_512") end)
  end

  test "a failed page keeps the place and is tried again" do
    store = store(3)
    copying()
    now = waited()
    Store.set(store, %{fail: {"PUT", "/collections/engram_notes/points/vectors"}})
    assert capture_log(fn -> assert {:snooze, 60} = FillDense4.run(now: now) end) =~ "page failed"
    assert state() == "filling"
    Store.set(store, %{fail: nil})
    assert :ok = FillDense4.run(now: now)
    assert state() == "verified"
  end

  test "stands still above 75% disk and while the optimizer is behind" do
    copying()

    for behind <- [%{used: 76}, %{status: "yellow"}] do
      clear()
      Cursor.reset("dense4_512_fill")
      store = store(3, behind)
      now = waited()
      assert {:snooze, 60} = FillDense4.run(now: now)
      assert Store.points(store) == old_points(3)
    end
  end

  describe "the read switch" do
    test "is refused until the copy is verified, and back at once when off" do
      store(3)
      on([:dense4_read])
      copying()
      assert DenseVectors.read_name(@col) == "dense"
      now = waited()
      assert DenseVectors.read_name(@col) == "dense"
      assert :ok = FillDense4.run(now: now)
      assert DenseVectors.read_name(@col) == "dense4_512"

      requests()
      assert {:ok, []} = Qdrant.search(@col, @new, user_id: Ecto.UUID.generate(), limit: 5)
      assert [{_, _, %{"using" => "dense4_512", "params" => params}}] = requests()
      assert params["hnsw_ef"] == 512
      if q = params["quantization"], do: assert(q["oversampling"] == 4.0)

      off(:dense4_read)
      assert DenseVectors.read_name(@col) == "dense"
    end

    test "goes back to 16-bit when a point is written without its 4-bit vector" do
      store = store(3)
      on([:dense4_read])
      copying()
      assert :ok = FillDense4.run(now: waited())
      assert DenseVectors.read_name(@col) == "dense4_512"

      off(:dense4_write)
      assert :ok = upsert(id(1), @new)
      assert Store.points(store)[id(1)] == %{"dense" => @new}
      assert state() == "filling"

      # Even once this node writes both again.
      on([:dense4_write])
      assert DenseVectors.read_name(@col) == "dense"
      assert :ok = FillDense4.run(now: waited())
      assert Store.points(store)[id(1)] == both(@new)
      assert DenseVectors.read_name(@col) == "dense4_512"
    end

    test "the hourly count takes it back when it finds a point without one" do
      store = store(3)
      on([:dense4_read])
      copying()
      assert :ok = FillDense4.run(now: waited())
      Store.put_point(store, id(9), %{"dense" => @old})

      assert capture_log(fn -> assert {:snooze, 60} = FillDense4.run() end) =~
               "points missing the 4-bit vector = 1"

      assert DenseVectors.read_name(@col) == "dense"
    end
  end

  describe "a write" do
    test "stores both while the flag is on, or this node has not loaded its flags" do
      store = store(0)
      on([:dense4_write])
      assert :ok = upsert("a", @new)
      off(:dense4_write)
      use_source({:file, "/nonexistent.json"})
      assert :ok = upsert("b", @new)
      assert Store.points(store) == %{"a" => both(@new), "b" => both(@new)}
    end

    test "is refused while the flag is on and the collection was never read" do
      store = store(0, %{fail: {"GET", "/collections/engram_notes"}})
      on([:dense4_write])
      assert {:error, :collection_unreadable} = upsert("a", @new)
      assert Store.points(store) == %{}
    end

    test "is refused while neither the flags nor the collection were read" do
      store = store(0, %{fail: {"GET", "/collections/engram_notes"}})
      use_source({:file, "/nonexistent.json"})
      assert {:error, :collection_unreadable} = upsert("a", @new)
      assert Store.points(store) == %{}
    end

    test "still goes through with every flag off and the collection never read" do
      store = store(0, %{fail: {"GET", "/collections/engram_notes"}})
      assert :ok = upsert("a", @new)
      assert Store.points(store) == %{"a" => %{"dense" => @new}}
    end

    test "is sent again under the names left when the 16-bit vector was just dropped" do
      store = store(0)
      on([:dense4_write])
      assert :ok = upsert("a", @new)
      Store.set(store, %{vectors: ["dense4_512"]})
      assert :ok = upsert("b", @new)
      assert Store.points(store)["b"] == %{"dense4_512" => @new}
      # From then on no flag points anything at the vector that is gone.
      Enum.each([:dense4_write, :dense4_read], &off/1)
      assert DenseVectors.read_name(@col) == "dense4_512"
      assert DenseVectors.copy_names(@col) == ["dense4_512"]
    end
  end

  # The store refuses a vector of another size than its field's, as the server.
  describe "the 4-bit vector holds the first 512 numbers" do
    defp long(dims), do: Enum.map(1..dims, &(&1 / 1))

    defp find(vector),
      do: Qdrant.search(@col, vector, user_id: Ecto.UUID.generate(), limit: 5)

    test "in the add, the fill, a write and a search, also after the delete" do
      vector = long(1024)
      first = Enum.take(vector, 512)

      store =
        store(0, %{
          vectors: ["dense"],
          dims: %{"dense" => 1024},
          points: %{id(1) => %{"dense" => vector}}
        })

      on([:dense4_add, :dense4_read])
      copying()
      now = waited()
      assert Store.get(store).dims == %{"dense" => 1024, "dense4_512" => 512}
      assert :ok = FillDense4.run(now: now)
      # Packed, as an index pass sends it.
      assert :ok = upsert(id(2), Engram.Native.pack_f32(vector))

      for {_id, held} <- Store.points(store),
          do: assert(held == %{"dense" => vector, "dense4_512" => first})

      assert {:ok, []} = find(vector)
      assert {_, _, %{"using" => "dense4_512", "query" => query}} = List.last(requests())
      assert query == first

      off(:dense4_read)
      assert {:ok, []} = find(vector)
      assert {_, _, %{"using" => "dense", "query" => query}} = List.last(requests())
      assert query == vector

      # Deleted by another node. The 512 numbers read back are written again as
      # they are: an unchanged chunk is not embedded again.
      Store.set(store, %{vectors: ["dense4_512"], points: %{id(1) => %{"dense4_512" => first}}})
      assert {:ok, [%{vector: back}]} = Qdrant.retrieve(@col, [id(1)], with_vector: true)
      assert back == first
      assert :ok = upsert(id(3), Engram.Native.pack_f32(back))
      assert :ok = upsert(id(4), vector)
      for {_id, held} <- Store.points(store), do: assert(held == %{"dense4_512" => first})
      assert {:ok, []} = find(vector)
    end

    test "in the meaning half of a hybrid search" do
      vector = long(1024)

      query = fn using ->
        opts = [using: using, user_id: Ecto.UUID.generate()]
        body = Qdrant.hybrid_search_body(vector, %{indices: [1], values: [0.5]}, opts)
        hd(body.searches).query
      end

      assert query.("dense4_512") == Enum.take(vector, 512)
      assert query.("dense") == vector
    end

    test "or all of a shorter one" do
      on([:dense4_add, :dense4_write])

      for {dims, kept} <- [{300, 300}, {512, 512}, {768, 512}] do
        clear()
        store = store(0, %{vectors: ["dense"], dims: %{"dense" => dims}})
        assert :ok = FillDense4.run()
        assert Store.get(store).dims["dense4_512"] == kept
        assert :ok = upsert("a", long(dims))
        assert Store.points(store)["a"]["dense4_512"] == Enum.take(long(dims), kept)
      end
    end

    # Staging's, made by the release before this one, whose nodes may still run.
    test "beside an older `dense4` of 1,024, which is never written, read or trusted" do
      vector = long(1024)

      store =
        store(0, %{
          vectors: ["dense", "dense4"],
          dims: %{"dense" => 1024, "dense4" => 1024},
          points: %{id(1) => %{"dense" => vector, "dense4" => vector}}
        })

      old_row = %{"collection" => @col, "state" => "verified", "on_disk" => true}
      Cursor.put("dense4_fill", old_row)

      on([:dense4_read, :dense4_write])
      assert :ok = upsert(id(2), vector)
      assert Store.points(store)[id(2)] == %{"dense" => vector}
      assert {:ok, []} = find(vector)
      assert {_, _, %{"using" => "dense"}} = List.last(requests())

      on([:dense4_add, :dense4_fill])
      assert :ok = FillDense4.run(now: waited())
      assert Store.get(store).vectors == ["dense", "dense4", "dense4_512"]

      for {_id, held} <- Store.points(store),
          do: assert(held["dense4_512"] == Enum.take(vector, 512))

      assert DenseVectors.read_name(@col) == "dense4_512"
      assert Cursor.get("dense4_fill") == old_row
      # What the fill asks a node, so one of the older release counts as behind.
      refute function_exported?(DenseVectors, :dual_writes, 0)
    end
  end

  test "a node that remembers both vectors finds the drop, even with every flag off" do
    store = store(0)
    assert DenseVectors.read_name(@col) == "dense"
    Store.set(store, %{vectors: ["dense4_512"]})

    # A minute later.
    key = {Qdrant.base_url(), @col}
    {:ok, {known, at}} = Engram.Cache.get(:qdrant_keyword_vector, key)
    :ok = Engram.Cache.put(:qdrant_keyword_vector, key, {known, at - 60_000})

    assert DenseVectors.read_name(@col) == "dense"
    assert eventually(fn -> DenseVectors.read_name(@col) == "dense4_512" end)
  end

  test "a stored vector is still read back right after the 16-bit one was dropped" do
    store = store(0, %{points: %{"a" => both(@old)}})
    read = fn -> Qdrant.retrieve(@col, ["a"], with_vector: true) end
    assert {:ok, [%{vector: vector}]} = read.()
    assert vector == @old

    # Dropped by another node; this one still remembers both names.
    Store.set(store, %{vectors: ["dense4_512"], points: %{"a" => %{"dense4_512" => @old}}})
    assert {:ok, [%{vector: vector}]} = read.()
    assert vector == @old
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(fun, tries - 1)
    end
  end
end
