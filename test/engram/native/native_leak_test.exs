defmodule Engram.NativeLeakTest do
  # async: false — reads the process-wide native heap counter.
  use ExUnit.Case, async: false

  alias Engram.NativeLeak

  # Each new note put into a name index keeps native memory for as long as
  # the index lives: a native-heap allocation the test controls.
  setup do
    {:ok, index, _} = Engram.Native.name_index_build(:crypto.strong_rand_bytes(32), "", "", [])

    %{
      keep: fn ->
        Engram.Native.name_index_put(index, :crypto.strong_rand_bytes(16), "a.md", "a")
      end
    }
  end

  test "a one-time cache filled after the first calls is not a leak", %{keep: keep} do
    # What the regex crate's match-cache pool and the envelope's zstd
    # contexts do: the first call on a thread no earlier call reached keeps a
    # cache for good. A dirty NIF runs on whichever dirty CPU thread is free,
    # which no warm-up can choose, so that first call can come at any point.
    n = :counters.new(1, [])

    NativeLeak.assert_no_leak(fn ->
      :counters.add(n, 1, 1)
      if :counters.get(n, 1) == 50, do: keep.()
    end)
  end

  test "memory kept on every call fails", %{keep: keep} do
    assert_raise ExUnit.AssertionError, fn -> NativeLeak.assert_no_leak(keep) end
  end

  test "memory kept on every 100th call fails", %{keep: keep} do
    n = :counters.new(1, [])

    assert_raise ExUnit.AssertionError, fn ->
      NativeLeak.assert_no_leak(fn ->
        :counters.add(n, 1, 1)
        if rem(:counters.get(n, 1), 100) == 0, do: keep.()
      end)
    end
  end

  test "native work in another process fails the check", %{keep: keep} do
    # The counter is process-wide: what an async test module's neighbours
    # allocate lands in the window. lang_detect_test (async) failed all 10
    # windows in CI with 2.8-602 KB deltas from the rest of the suite (#2818).
    # The checked function keeps nothing; a neighbour keeps memory while
    # it runs (synchronously, so every window sees it).
    neighbour = Task.async(fn -> neighbour_loop(keep) end)

    assert_raise ExUnit.AssertionError, fn ->
      NativeLeak.assert_no_leak(fn ->
        send(neighbour.pid, {:keep, self()})
        assert_receive :kept
      end)
    end

    send(neighbour.pid, :stop)
    Task.await(neighbour)
  end

  test "every module reading the native heap counter is async: false" do
    async =
      for path <- Path.wildcard("test/**/*_test.exs"),
          src = File.read!(path),
          src =~ ~r/assert_no_leak|live_bytes\(/,
          src =~ ~r/use ExUnit\.Case,\s*async: true|use Engram\.\w+Case,\s*async: true/,
          do: path

    assert async == []
  end

  defp neighbour_loop(keep) do
    receive do
      {:keep, from} ->
        keep.()
        send(from, :kept)
        neighbour_loop(keep)

      :stop ->
        :ok
    end
  end
end
