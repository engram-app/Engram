defmodule EngramWeb.LargeFrameTest do
  @moduledoc """
  Which process gets which collection message after a large frame. The
  retention it removes is measured end to end in
  `EngramWeb.LargeFrameCollectTest` (connection) and
  `EngramWeb.CrdtChannelLargeFrameTest` (channel). Its HTTP counterpart is
  `EngramWeb.LargeJson`.
  """
  use ExUnit.Case, async: true

  alias EngramWeb.LargeFrame

  # Runs `collect_after(bytes)` in a fresh process labelled `label` and
  # returns what it queued to itself.
  defp queued(label, bytes) do
    test_pid = self()

    spawn(fn ->
      if label, do: Process.put(:"$process_label", label)
      :ok = LargeFrame.collect_after(bytes)
      {:messages, msgs} = Process.info(self(), :messages)
      send(test_pid, {:queued, msgs})
    end)

    assert_receive {:queued, msgs}
    msgs
  end

  defp big, do: LargeFrame.threshold() + 1

  test "the socket transport gets Phoenix's own :garbage_collect" do
    assert queued({Phoenix.Socket, EngramWeb.UserSocket, nil}, big()) == [:garbage_collect]
  end

  test "a crdt channel gets the message its handle_info collects on" do
    assert queued({Phoenix.Channel, EngramWeb.CrdtChannel, "crdt:1:2"}, big()) ==
             [:collect_large_frame]
  end

  # These have no handle_info clause for it: the message would crash them.
  test "other channels and unlabelled processes get nothing" do
    assert queued({Phoenix.Channel, EngramWeb.SyncChannel, "sync:1:2"}, big()) == []
    assert queued({Phoenix.Channel, EngramWeb.UserChannel, "user:1"}, big()) == []
    assert queued(nil, big()) == []
  end

  test "a frame at or under 256 KB queues nothing" do
    assert LargeFrame.threshold() == 262_144
    label = {Phoenix.Socket, EngramWeb.UserSocket, nil}
    assert queued(label, LargeFrame.threshold()) == []
    assert queued(label, 10_000) == []
  end
end
