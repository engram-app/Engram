defmodule EngramWeb.LargeJsonTest do
  @moduledoc """
  When `EngramWeb.LargeJson.send/2` collects the request process. A forced
  full sweep costs a few hundred microseconds of scheduler time on a
  request-sized heap, so it only pays for itself when the reply pinned a lot
  of binary memory. A typical note (a few KB) must not trigger one: every
  web note read and most MCP tool replies carry a string over 1 KB.
  """
  use ExUnit.Case, async: true

  import Bitwise

  alias EngramWeb.LargeJson

  # Runs `send/2` in a fresh process that never collects on its own (huge
  # heap and binary heap minimums), and returns the major collections it
  # went through, from its garbage-collection trace.
  defp major_gcs(term) do
    parent = self()
    ref = make_ref()

    pid =
      :erlang.spawn_opt(
        fn ->
          receive do
            {^ref, :go} -> :ok
          end

          conn = LargeJson.send(Phoenix.ConnTest.build_conn(), term)
          send(parent, {ref, :done, conn.status})
        end,
        [{:min_heap_size, 1 <<< 22}, {:min_bin_vheap_size, 1 <<< 30}]
      )

    1 = :erlang.trace(pid, true, [:garbage_collection, {:tracer, self()}])
    send(pid, {ref, :go})

    assert_receive {^ref, :done, 200}, 10_000
    drain(pid, 0)
  end

  defp drain(pid, n) do
    receive do
      {:trace, ^pid, :gc_major_start, _} -> drain(pid, n + 1)
      {:trace, ^pid, _event, _} -> drain(pid, n)
    after
      100 -> n
    end
  end

  test "a reply carrying a typical note (a few KB) is not followed by a collection" do
    note = String.duplicate("a line of a note\n", 200)
    assert byte_size(note) > Engram.JsonStrings.min_bytes()
    assert byte_size(note) < LargeJson.collect_bytes()

    assert major_gcs(%{note: %{content: note, path: "a.md"}}) == 0
  end

  test "a reply carrying collect_bytes or more is followed by one collection" do
    note = String.duplicate("a line of a note\n", div(LargeJson.collect_bytes(), 17) + 1)

    assert major_gcs(%{note: %{content: note, path: "a.md"}}) == 1
  end

  test "a shared Text counts its unescaped size" do
    small = Engram.JsonStrings.Text.new(String.duplicate("x", 4_096))
    big = Engram.JsonStrings.Text.new(String.duplicate("x", LargeJson.collect_bytes()))

    assert major_gcs(%{"text" => small}) == 0
    assert major_gcs(%{"text" => big}) == 1
  end

  # A 40 KB page of a 2 MB note left the whole note pinned.
  test "a small Text made from a large one is followed by one collection" do
    page = Engram.JsonStrings.Text.new("a page", LargeJson.collect_bytes())
    assert major_gcs(%{"text" => page}) == 1
  end
end
