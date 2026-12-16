defmodule EngramWeb.LargeFrame do
  @moduledoc """
  Collects garbage in the process that just handled a WebSocket frame over
  `threshold/0` bytes, instead of leaving the frame's bytes referenced until
  that process happens to collect.

  Why: a binary over 64 bytes lives off-heap and is freed only once every
  process that referenced it has collected. A connection or channel that has
  handled a large frame allocates little afterwards, so it may not collect
  for a long time. Bandit hibernates an idle connection and Phoenix an idle
  channel after 15 s, but a connection in a first sync or an import is never
  idle that long. Prod, 2026-12-13: binary memory rose ~62 MB over 3 minutes
  of 0.5-0.8 MB crdt frames, then fell in one step.

  Measured with Bandit 1.15 and Phoenix 1.8.17, 600 KB frames: without this,
  a connection held 1.8-2.4 MB and a crdt channel 0.6 MB per frame (2.4 MB
  after 10 frames) until the 15 s hibernate; with it, both held 0 B within
  30 ms. One collection of either process took 5-20 µs, against ~15 ms to
  handle the frame. `fullsweep_after` (a Bandit/WebSockAdapter option) was
  measured too and dropped: with it set to 0 a connection still held 2.4 MB
  after 3 frames, because it changes how a collection runs, not when.

  `EngramWeb.LargeJson` is the HTTP counterpart. It collects in line, after
  the reply is sent, at 64 KB of note strings; a frame's work ends in Phoenix
  code we do not own, so here the collection is queued instead.

  The collection runs after the frame, never during it: the caller only
  queues a message, which the process handles once the current frame (and
  its reply) is done and the frame's terms are dead. Which message depends
  on the process, read from the label Phoenix gives it:

    * the socket transport (the Bandit connection process): `:garbage_collect`,
      which `Phoenix.Socket` handles itself;
    * an `EngramWeb.CrdtChannel`: `:collect_large_frame`, which the channel
      handles by collecting and then asking its transport to collect (the
      transport holds a large reply after writing it);
    * anything else: nothing. Other channels carry no note bytes and have no
      clause for the message.

  Not covered: fastlane broadcasts. `serializer.fastlane!/1` runs once in the
  broadcasting process (a request, an Oban job, `Engram.Notes.FanoutPacer`,
  or a remote node's PubSub worker), before Phoenix sends the encoded frame
  to each subscribed transport, so a collection queued from it would reach
  a transport before the frame. The transport handles the frame in
  `Phoenix.Socket.__info__/2`, which an app socket cannot override. So a
  large broadcast on `sync:` (the full Yjs state `Engram.Notes.CrdtDeliver`
  sends to idle devices, up to 5 MB) stays referenced by every receiving
  connection until it collects on its own. One encoded copy per node is
  shared by all of them, so it costs its size once, not once per device.
  """

  @threshold 262_144

  @doc "Frames over this many bytes trigger a collection (256 KB)."
  @spec threshold() :: 262_144
  def threshold, do: @threshold

  @doc """
  Queues a collection in the calling process when `bytes` is over
  `threshold/0` and the process is one that handles it (see moduledoc).
  """
  @spec collect_after(non_neg_integer()) :: :ok
  def collect_after(bytes) when bytes > @threshold do
    {pid, label} = target()

    case label do
      {Phoenix.Socket, _handler, _id} -> send(pid, :garbage_collect)
      {Phoenix.Channel, EngramWeb.CrdtChannel, _topic} -> send(pid, :collect_large_frame)
      _ -> :ok
    end

    :ok
  end

  def collect_after(_bytes), do: :ok

  # Phoenix >= 1.8.19 decodes a message over a 16th of `:max_parse_heap_size`
  # (625 KB with the endpoint's 10_000_000 words) in a short-lived worker, so the serializer runs in an
  # unlabelled child of the socket transport. The transport is the process
  # that holds the frame, so the collection goes to the worker's parent.
  defp target do
    case Process.get(:"$process_label") do
      nil -> parent_target()
      label -> {self(), label}
    end
  end

  defp parent_target do
    with {:parent, parent} when is_pid(parent) <- Process.info(self(), :parent),
         {:dictionary, dict} <- Process.info(parent, :dictionary),
         {Phoenix.Socket, _, _} = label <- dict[:"$process_label"] do
      {parent, label}
    else
      _ -> {self(), nil}
    end
  end
end
