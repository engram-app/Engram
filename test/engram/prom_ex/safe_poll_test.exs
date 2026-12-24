defmodule Engram.PromEx.SafePollTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Engram.PromEx.SafePoll

  test "a repo that has not started yet skips the tick with no read and no warning" do
    log =
      capture_log(fn ->
        assert SafePoll.run("boot", fn -> raise "read" end, [__MODULE__.NotStarted]) == :skip
      end)

    refute log =~ "boot gauge"
  end

  test "a failed read on a running repo still warns, without its message" do
    log =
      capture_log(fn ->
        assert SafePoll.run("late", fn -> raise "message-of-the-failed-read" end) == :skip
      end)

    assert log =~ "late gauge poll skipped: RuntimeError"
    refute log =~ "message-of-the-failed-read"
  end
end
