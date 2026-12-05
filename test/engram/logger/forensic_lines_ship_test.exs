defmodule Engram.Logger.ForensicLinesShipTest do
  # Lines operators rely on for forensics are info in a category Fluent Bit does
  # not ship (:sync, :data). They only reach Loki, and survive ShipFilter, with
  # the per-entry marker. Static scan: each call must carry ship_to_loki.
  use ExUnit.Case, async: true

  alias Engram.Logger.{Category, Metadata}

  @lines [
    {"lib/engram/folders/wire.ex", ~s("folder_op")},
    {"lib/engram/notes.ex", ~s("note_id_relocated")},
    {"lib/engram/attachments.ex", ~s("attachment blob healed from client")},
    {"lib/engram/notes/lineage_audit.ex", ~s("lineage audit progress")},
    {"lib/engram/workers/reconcile_attachment_blobs.ex",
     ~s("attachment reconcile: bucket versions unavailable)},
    {"lib/engram/workers/reconcile_attachment_blobs.ex",
     ~s("attachment blobs restored from bucket versions")}
  ]

  for {file, msg} <- @lines do
    test "#{msg} in #{file} carries the ship marker" do
      src = File.read!(unquote(file))
      [_, rest] = String.split(src, unquote(msg), parts: 2)
      call = rest |> String.split("Logger.", parts: 2) |> hd()
      assert call =~ "ship_to_loki", "#{unquote(msg)} would be dropped by ShipFilter"
    end
  end

  test "an info :sync line with the marker ships; without it does not" do
    refute Category.ships?(:info, Map.new(Metadata.with_category(:info, :sync)))

    assert Category.ships?(
             :info,
             :info |> Metadata.with_category(:sync) |> Metadata.ship_to_loki() |> Map.new()
           )
  end
end
