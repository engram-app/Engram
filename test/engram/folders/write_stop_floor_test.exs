defmodule Engram.Folders.WriteStopFloorTest do
  # S5 (Engram#2523) is a write stop: from it, a note under a renamed folder
  # keeps its old stored path. Release A ships the moved-folder feed and the
  # shown-path announces; the rollback floor is above A
  # (`Engram.Release.FloorTest` pins it).
  #
  # No plugin floor: plugins older than S4 learn such a move from the
  # moved-folder feed (`Engram.Sync.moved_feed?/1`), so they keep syncing.
  use ExUnit.Case, async: true

  import Engram.Test.Opaque

  alias Engram.Folders.WriteStop
  alias Engram.PluginVersion
  alias Engram.Sync

  test "plugins older than S4 still sync, and get the moved-folder feed" do
    assert PluginVersion.supported?(PluginVersion.compiled_minimum())
    assert Sync.moved_feed?(PluginVersion.compiled_minimum())
    assert Sync.moved_feed?("1.39.3")
    assert Sync.moved_feed?("1.39.4-pr.689.g23b5eee")
  end

  # 1.40.0 shipped without working moved-folder handling (e2e test_108: no
  # notes or attachments under an uncascaded-moved folder), so no released
  # plugin may skip the feed until one is proven to handle it.
  test "released plugins at and past 1.40.0 still get the moved-folder feed" do
    assert Sync.moved_feed?("1.40.0")
    assert Sync.moved_feed?("1.41.0")
    assert Sync.moved_feed?("2.0.0")
    refute Sync.moved_feed?(WriteStop.s4_plugin())
  end

  # Lowering s4_plugin turns the moved-folder feed off for real clients, so
  # it needs a plugin proven to apply such moves (moduledoc preconditions).
  test "s4_plugin stays the sentinel until a folder-move plugin is verified" do
    # Opaque: the constant is nil today; the arm below is for when it is set.
    case opaque(WriteStop.verified_folder_move_plugin()) do
      nil -> assert WriteStop.s4_plugin() == "999.0.0"
      v -> assert Version.compare(WriteStop.s4_plugin(), v) != :lt
    end
  end

  test "a client with no readable version gets the moved-folder feed" do
    assert Sync.moved_feed?(nil)
    assert Sync.moved_feed?("not-a-version")
  end
end
