defmodule Engram.Workers.DropDenseVectorsTest do
  @moduledoc """
  What refuses the delete of the 16-bit vectors. How a drop is ordered, waits
  and runs once is shared and tested in `Engram.Workers.DropKeywordVectorsTest`.
  async: false: the flags live in node-wide :persistent_term.
  """
  use Engram.DataCase, async: false

  import Engram.ServiceFlagsHelpers
  import ExUnit.CaptureLog

  alias Engram.FakeDenseStore, as: Store
  alias Engram.Maintenance.Cursor
  alias Engram.ServiceConfig
  alias Engram.Workers.DropDenseVectors, as: Drop

  @col "engram_notes"
  @delete "/collections/#{@col}/vectors/dense"
  @caches [:qdrant_keyword_vector, :dense4_verified, :qdrant_version]
  @vector [1.0, 0.0, 0.0, 0.0]
  @peer :"engram@10.0.0.9"

  setup do
    clear()
    on_exit(&clear/0)
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    store =
      Store.start(%{
        vectors: ["dense", "dense4_512"],
        points: %{"a" => %{"dense" => @vector, "dense4_512" => @vector}}
      })

    fill(%{})
    # The 4-bit flags come from the flags file here, as on prod.
    ServiceConfig.put_override(:service_overrides_enabled, true)
    %{store: store, now: DateTime.utc_now(:second)}
  end

  defp clear, do: Enum.each(@caches, &Engram.Cache.clear_local/1)

  defp fill(fields) do
    row = %{"collection" => @col, "state" => "verified", "on_disk" => true}
    Cursor.put("dense4_512_fill", Map.merge(row, fields))
    Engram.Cache.clear_local(:dense4_verified)
  end

  defp flags do
    at = DateTime.utc_now(:second) |> DateTime.add(-3600) |> DateTime.to_iso8601()

    %{
      "dense4_write" => true,
      "dense4_read" => true,
      "dense_vector_drop" => %{"collection" => @col, "backup" => "b1", "backup_at" => at},
      "dense_vector_drop_confirm" => "no-undo:" <> @col
    }
  end

  defp state, do: Cursor.get("dense_vector_drop")["state"]
  defp later(ctx), do: DateTime.add(ctx.now, 1800)
  defp run(now, opts \\ []), do: capture_log(fn -> assert :ok = Drop.run([now: now] ++ opts) end)
  defp refute_deleted, do: refute_received({:store, "DELETE", _, _})

  test "armed, then the 16-bit vector is deleted and the 4-bit one serves", ctx do
    start_flags(flags())
    assert run(ctx.now) =~ "dense vector drop armed"
    refute_deleted()

    log = run(later(ctx))
    assert log =~ "deleting the stored 16-bit dense vectors, no undo"
    assert_received {:store, "DELETE", @delete, _}
    assert state() == "done"
    assert Store.points(ctx.store) == %{"a" => %{"dense4_512" => @vector}}

    run(DateTime.add(ctx.now, 7200))
    refute_deleted()
  end

  test "one flag alone, or none, does nothing", ctx do
    path = start_flags(%{})

    for key <- ["dense_vector_drop", "dense_vector_drop_confirm"] do
      write_flags(path, Map.delete(flags(), key))
      run(ctx.now)
      run(later(ctx))
      assert state() == nil
    end

    refute_deleted()
  end

  test "refused while searches read the 16-bit vector", ctx do
    doc = flags()
    path = start_flags(doc)

    for change <- [%{"dense4_read" => false}, %{"dense4_write" => false}] do
      write_flags(path, doc)
      run(ctx.now)
      assert state() == "armed"
      write_flags(path, Map.merge(doc, change))
      assert run(later(ctx)) =~ "refused"
      assert state() == nil
    end

    refute_deleted()
  end

  test "refused while the copy is not verified, not on disk, or a point lacks it", ctx do
    start_flags(flags())

    for row <- [%{"state" => "filling"}, %{"on_disk" => false}, %{"collection" => "other"}] do
      fill(row)
      assert run(ctx.now) =~ "refused"
      assert state() == nil, inspect(row)
    end

    fill(%{})
    run(ctx.now)
    assert state() == "armed"
    Store.put_point(ctx.store, "b", %{"dense" => @vector})
    assert run(later(ctx)) =~ "points_without_4bit"
    assert state() == nil
    refute_deleted()
  end

  test "refused while another node reads the 16-bit vector, or just booted", ctx do
    start_flags(flags())
    run(ctx.now)
    opts = [peers: fn -> [@peer] end, multicall: fn [@peer] -> [{:ok, 0}] end]
    assert run(later(ctx), opts) =~ "refused"

    run(ctx.now)
    ServiceConfig.put_override(:keyword_drop_quiet_ms, 10 ** 12)
    assert run(later(ctx)) =~ "refused"
    assert state() == nil
    refute_deleted()
  end

  test "a read switch flipped back at the source, not polled yet, stops it", ctx do
    doc = flags()
    path = start_flags(doc)
    run(ctx.now)
    File.write!(path, Jason.encode!(%{doc | "dense4_read" => false}))
    assert run(later(ctx)) =~ "store_flags_changed"
    refute_deleted()
  end
end
