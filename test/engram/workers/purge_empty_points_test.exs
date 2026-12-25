defmodule Engram.Workers.PurgeEmptyPointsTest do
  @moduledoc """
  The removal of the stored points that hold no vector: counted first, deleted
  only when confirmed and every node leaves them out, never one with a vector.
  async: false: the caches are node-wide.
  """
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.FakeDenseStore, as: Store
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.ChunkPoint
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant
  alias Engram.Workers.PurgeEmptyPoints, as: Purge

  @col "engram_notes"
  @dense %{"dense" => [1.0, 0.0, 0.0, 0.0]}
  @peer :"engram@10.0.0.9"

  setup do
    clear()
    on_exit(&clear/0)
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    user = insert(:user)
    vault = insert(:vault, user: user)
    store = Store.start(%{keyword: false})
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:keyword_read, :tantivy)
    ServiceConfig.put_override(:keyword_sparse_write, false)
    ServiceConfig.put_override(:empty_point_skip, true)
    Qdrant.probe_keyword_vector(@col)

    %{store: store, user: user, vault: vault, note: insert(:note, user: user, vault: vault)}
  end

  defp clear,
    do:
      Enum.each(
        [:qdrant_keyword_vector, :rebuild, :qdrant_pressure, :qdrant_version],
        &Engram.Cache.clear_local/1
      )

  # `held`: the point's vectors. `row`: columns over the defaults, or nil for a
  # point no row names.
  defp point(ctx, held, row \\ []) do
    id = Ecto.UUID.generate()
    Store.put_point(ctx.store, id, held)

    if row do
      fields = [point_id: id, note_id: ctx.note.id, user_id: ctx.user.id, slice_sum: 7]
      position = System.unique_integer([:positive, :monotonic])

      ChunkPoint
      |> struct!(Keyword.merge([position: position] ++ fields, row))
      |> Repo.insert!(skip_tenant_check: true)
    end

    id
  end

  defp marked do
    from(p in ChunkPoint, where: p.no_point, select: p.point_id)
    |> Repo.all(skip_tenant_check: true)
    |> Enum.sort()
  end

  defp stored(ctx), do: ctx.store |> Store.points() |> Map.keys() |> Enum.sort()

  defp count_only, do: ServiceConfig.put_override(:empty_point_purge, true)

  defp confirm do
    count_only()
    ServiceConfig.put_override(:empty_point_purge_confirm, "no-undo:" <> @col)
  end

  # Every node has left the points out for 10 minutes.
  defp waited do
    now = System.system_time(:second)
    assert {:snooze, 60} = Purge.run(now: now)
    assert {:snooze, 60} = Purge.run(now: now + 300)
    now + 600
  end

  defp deletes(n \\ 0) do
    receive do
      {:store, "POST", "/collections/engram_notes/points/delete", _} -> deletes(n + 1)
      {:store, _, _, _} -> deletes(n)
    after
      0 -> n
    end
  end

  test "off, the default: no request, no row", ctx do
    point(ctx, %{})
    _ = deletes()
    assert :ok = Purge.run()
    refute_received {:store, _, _, _}
    assert Cursor.get("empty_points") == nil
  end

  test "without the confirmation it only counts", ctx do
    count_only()
    ids = Enum.sort([point(ctx, %{}), point(ctx, %{}), point(ctx, @dense)])

    log = capture_log(fn -> assert :ok = Purge.run() end)

    assert log =~ "2 of 3 hold no vector"
    assert stored(ctx) == ids
    assert marked() == []

    # Another collection's confirmation is none.
    ServiceConfig.put_override(:empty_point_purge_confirm, "no-undo:other")
    assert :ok = Purge.run()
    assert deletes() == 0
  end

  test "confirmed, it deletes the points with no vector and marks their rows", ctx do
    confirm()
    empty = Enum.sort(for _ <- 1..3, do: point(ctx, %{}))
    Store.set(ctx.store, %{vectors: ["dense", "dense4_512"]})
    vector = @dense["dense"]

    kept =
      for held <- [@dense, %{"dense4_512" => vector}, Map.put(@dense, "dense4_512", vector)],
          do: point(ctx, held)

    now = waited()
    assert deletes() == 0
    log = capture_log(fn -> assert :ok = Purge.run(now: now) end)

    assert stored(ctx) == Enum.sort(kept)
    assert marked() == empty
    assert log =~ "0 of 3 hold no vector"
  end

  test "it leaves a point no row names, and one whose text only the point may hold", ctx do
    confirm()
    kept = Enum.sort([point(ctx, %{}, nil), point(ctx, %{}, slice_sum: nil)])
    assert :ok = Purge.run(now: waited())
    assert stored(ctx) == kept
    assert marked() == []
  end

  test "it waits while a node writes empty points, and starts over after one did", ctx do
    confirm()
    id = point(ctx, %{})
    behind = [peers: fn -> [@peer] end, multicall: fn _ -> [{:ok, 0}] end]
    old = [peers: fn -> [@peer] end, multicall: fn _ -> [{:error, {:exception, :undef, []}}] end]
    now = System.system_time(:second)

    assert {:snooze, 60} = Purge.run(now: now)
    assert :ok = Purge.run([now: now + 300] ++ behind)
    assert :ok = Purge.run([now: now + 301] ++ old)
    assert {:snooze, 60} = Purge.run(now: now + 660)
    assert {:snooze, 60} = Purge.run(now: now + 1_200)
    assert stored(ctx) == [id]
    assert :ok = Purge.run(now: now + 1_260)
    assert stored(ctx) == []
  end

  test "it never deletes while the empty points are still written", ctx do
    confirm()
    id = point(ctx, %{})
    now = waited()
    ServiceConfig.put_override(:empty_point_skip, false)
    assert :ok = Purge.run(now: now)
    assert stored(ctx) == [id]
    assert marked() == []
  end

  test "it stops between two pages when its flag goes off, and goes on from there", ctx do
    confirm()
    for _ <- 1..300, do: point(ctx, %{})
    now = waited()
    # A hop of one page.
    assert {:snooze, 1} = Purge.run(now: now, hop_ms: -1)
    assert length(stored(ctx)) == 44
    assert %{"offset" => offset, "deleted" => 256} = Cursor.get("empty_points")
    assert is_binary(offset)

    ServiceConfig.put_override(:empty_point_purge, false)
    assert :ok = Purge.run(now: now + 1)
    assert length(stored(ctx)) == 44

    ServiceConfig.put_override(:empty_point_purge, true)
    assert :ok = Purge.run(now: now + 2)
    assert stored(ctx) == []
    assert length(marked()) == 300
  end

  test "a point that gets its vector after the page was read stays, unmarked", ctx do
    confirm()
    [raced, empty] = [point(ctx, %{}), point(ctx, %{})]
    now = waited()
    Store.set(ctx.store, %{after_read: &Store.put_point(&1, raced, @dense)})

    assert :ok = Purge.run(now: now)

    assert Store.points(ctx.store) == %{raced => @dense}
    assert marked() == [empty]
  end

  test "a refused delete leaves marked rows, and the next walk deletes the points", ctx do
    confirm()
    id = point(ctx, %{})
    now = waited()
    ServiceConfig.put_override(:qdrant_retry, false)
    Store.set(ctx.store, %{fail: {"POST", "/collections/engram_notes/points/delete"}})

    capture_log(fn -> assert {:snooze, 60} = Purge.run(now: now) end)
    assert stored(ctx) == [id]
    assert marked() == [id]

    Store.set(ctx.store, %{fail: nil})
    assert :ok = Purge.run(now: now + 60)
    assert stored(ctx) == []
    assert marked() == [id]
  end

  test "a collection with no dense vector is refused: every point would match", ctx do
    confirm()
    point(ctx, @dense)
    now = waited()
    Store.set(ctx.store, %{vectors: []})
    log = capture_log(fn -> assert {:snooze, 60} = Purge.run(now: now) end)
    assert log =~ "page failed"
    assert deletes() == 0
  end
end
