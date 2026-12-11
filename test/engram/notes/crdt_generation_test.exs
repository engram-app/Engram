defmodule Engram.Notes.CrdtGenerationTest do
  use ExUnit.Case, async: true

  alias Engram.Notes.CrdtGeneration

  test "an absent or nil gen is generation 0 (every released client)" do
    assert {:ok, 0} = CrdtGeneration.from_payload(%{})
    assert {:ok, 0} = CrdtGeneration.from_payload(%{"gen" => nil})
    assert {:ok, 3} = CrdtGeneration.from_payload(%{"gen" => 3})
  end

  test "anything but a non-negative integer is refused" do
    for bad <- [-1, "1", 1.0, %{}, [1]],
        do: assert({:error, :bad_generation} = CrdtGeneration.from_payload(%{"gen" => bad}))
  end

  test "check/2: equal passes, behind is stale with the current gen, ahead retries" do
    assert :ok = CrdtGeneration.check(2, 2)
    assert {:error, {:lineage_stale, 2}} = CrdtGeneration.check(0, 2)
    assert {:error, :room_unavailable} = CrdtGeneration.check(3, 2)
  end

  test "room_generation/0 defaults to 0 and reads what bind put" do
    assert CrdtGeneration.room_generation() == 0
    :ok = CrdtGeneration.put_room_generation(4)
    assert CrdtGeneration.room_generation() == 4
  end
end
