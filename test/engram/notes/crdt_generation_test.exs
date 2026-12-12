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

  test "next/2: above the current generation, never below the floor" do
    assert CrdtGeneration.next(0, 0) == 1
    assert CrdtGeneration.next(5, 3) == 6
    assert CrdtGeneration.next(0, 1_765_000_000_000) == 1_765_000_000_000
    assert CrdtGeneration.next(1_765_000_000_000, 1_765_000_000_000) == 1_765_000_000_001
  end

  test "the default floor is the wall clock in milliseconds" do
    now = System.os_time(:millisecond)
    assert CrdtGeneration.clock_floor() >= now
  end

  test "ahead_reply/2 is the room_unavailable retry, naming the server's gen" do
    assert CrdtGeneration.ahead_reply("n", 0) == %{
             reason: "room_unavailable",
             gen: 0,
             doc_id: "n"
           }
  end

  test "room_generation/0 defaults to 0 and reads what bind put" do
    assert CrdtGeneration.room_generation() == 0
    :ok = CrdtGeneration.put_room_generation(4)
    assert CrdtGeneration.room_generation() == 4
  end

  describe "fenced_apply/3 (the one in-room generation fence)" do
    # A stand-in for a room push: runs the in-room fun here, as the room
    # would, after binding this process at generation 4. `after_fun` is what
    # the push returns once the fun ran.
    defp room_call(after_fun \\ :ok) do
      fn fun ->
        :ok = CrdtGeneration.put_room_generation(4)
        :ok = fun.(Yex.Doc.new())
        after_fun
      end
    end

    test "a room of the bytes' generation applies them" do
      assert {:applied, :done} = CrdtGeneration.fenced_apply(room_call(), 4, fn _ -> :done end)
    end

    test "a room of another generation applies nothing" do
      parent = self()
      fun = fn _ -> send(parent, :applied) end

      assert :lineage_moved = CrdtGeneration.fenced_apply(room_call(), 3, fun)
      refute_received :applied
    end

    # The rewriter's case: the room took the delta, then died on its refused
    # tail append. That is no write, and no signal is left behind.
    test "a room that failed after the apply answers with its failure" do
      call = room_call({:error, :room_gone})

      assert {:error, :room_gone} = CrdtGeneration.fenced_apply(call, 4, fn _ -> :ok end)
      refute_received {_ref, _signal}
    end

    test "a push that never ran the fun passes its result through" do
      call = fn _fun -> {:error, :room_gone} end
      assert {:error, :room_gone} = CrdtGeneration.fenced_apply(call, 4, fn _ -> :ok end)
    end

    # A real room replies to the push BEFORE its update handlers run (y_ex
    # replies, then appends the change to the tail). A room whose tail append
    # is refused on generation (`CrdtPersistence.lineage_moved!/2`) dies there,
    # after it answered :ok: the bytes were never stored, so it is no apply.
    test "a real room that dies on its tail append after answering is no apply" do
      {:ok, room} =
        Yex.Sync.SharedDoc.start(
          doc_name: "fenced-apply-dies-on-append",
          persistence: {__MODULE__.DiesOnAppend, 4}
        )

      call = fn fun ->
        try do
          Engram.Notes.CrdtRoom.update_doc(room, fun)
        catch
          :exit, _ -> {:error, :room_gone}
        end
      end

      insert = fn doc -> Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 0, "x") end

      assert {:error, :room_gone} = CrdtGeneration.fenced_apply(call, 4, insert)
      refute Process.alive?(room)
    end
  end

  defmodule DiesOnAppend do
    @moduledoc false
    # A room bound at generation `gen` whose every tail append is refused and
    # kills it, as `CrdtPersistence` does once a compaction moved the lineage.
    def bind(gen, _name, _doc) do
      :ok = CrdtGeneration.put_room_generation(gen)
      gen
    end

    def update_v1(_state, _update, _name, _doc), do: Process.exit(self(), :kill)
  end
end
