defmodule Engram.Native.YjsMergeGoldenTest do
  # Byte-for-byte CRDT merge output against an x86-generated golden. Runs on
  # both architectures (arm64-exunit in CI), so a yrs encoding difference off
  # x86 fails here instead of corrupting a synced note.
  use ExUnit.Case, async: true

  @golden "test/support/fixtures/yjs_merge_golden.json"
          |> File.read!()
          |> Jason.decode!()
  @external_resource "test/support/fixtures/yjs_merge_golden.json"

  for {name, expected} <- @golden do
    @name name
    @expected expected

    test "merge output is byte-identical: #{name}" do
      actual = Engram.YjsMergeGolden.build()[@name]
      assert actual["text"] == @expected["text"]
      assert actual["update_b64"] == @expected["update_b64"]
    end

    test "merge converges in either order: #{name}" do
      assert Engram.YjsMergeGolden.build()[@name]["order_independent"]
    end
  end

  test "golden covers every scenario" do
    assert Map.keys(@golden) |> Enum.sort() ==
             Map.keys(Engram.YjsMergeGolden.build()) |> Enum.sort()
  end
end
