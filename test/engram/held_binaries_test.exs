defmodule Engram.Test.HeldBinariesTest do
  @moduledoc """
  The per-process binary meter the memory-bound tests share
  (`Engram.Test.HeldBinaries`): it must see what the measured process and
  its linked tasks hold, count a binary once, leave out what existed
  before, and never read a dead process as settled.
  """
  use ExUnit.Case, async: true

  alias Engram.Test.HeldBinaries

  @mib 1_048_576

  defp big(n), do: :binary.copy(<<1>>, n * @mib)

  test "peak counts the process and the tasks it links, each binary once" do
    {result, peak} =
      HeldBinaries.peak(fn ->
        mine = big(4)

        task =
          Task.async(fn ->
            theirs = big(2)
            Process.sleep(100)
            byte_size(theirs) + byte_size(mine)
          end)

        Process.sleep(50)
        Task.await(task) + byte_size(mine)
      end)

    assert result == 10 * @mib
    assert peak >= 6 * @mib and peak < 7 * @mib, "peak #{peak}"
  end

  test "skip leaves out binaries that existed before the work" do
    held = big(8)

    {16, peak} =
      HeldBinaries.peak(
        fn ->
          slice = binary_part(held, 0, 16)
          Process.sleep(50)
          byte_size(slice)
        end,
        skip: HeldBinaries.ids(self())
      )

    assert peak < @mib, "peak #{peak}"
  end

  test "settles_below raises when the process is gone" do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert_raise ArgumentError, fn -> HeldBinaries.settles_below(pid, 1, 100) end
  end
end
