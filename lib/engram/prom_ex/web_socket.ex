defmodule Engram.PromEx.WebSocket do
  @moduledoc """
  PromEx plugin for WebSocket traffic: how many sockets are connected, how
  many frames move each way, and how many bytes.

  Events + metrics:

    * `[:engram, :websocket, :frame]` (from `EngramWeb.MeteredSerializer`) →
      `..._websocket_frames_total` and `..._websocket_frame_bytes_total`, tags
      `[:direction, :kind, :topic_prefix]`. `direction` is `:in | :out`; `kind`
      is `:push | :reply | :broadcast`. Broadcast frames count per delivering
      socket, not per broadcast.
    * `[:engram, :websocket, :connections]` (polled) →
      `..._websocket_connections`, tag `[:socket]`. One per transport process,
      i.e. per client connection.
    * `[:engram, :websocket, :count]` (polled) → `..._websocket_channels`, tag
      `[:topic_prefix]`. Joined channels; one connection hosts several.
    * `[:engram, :websocket, :socket_bytes]` (polled) →
      `..._websocket_channel_memory_bytes`, per-channel-process RAM.
    * `[:engram, :websocket, :process_residency]` (polled) →
      `..._websocket_process_binary_top_bytes`, `..._process_binary_bytes`
      and `..._process_message_queue_top`, tag `[:process_type]`: which kind
      of process (channel, connection, note room, index room, pacer, other)
      holds off-heap binaries or mail.
    * `[:engram, :websocket, :scan]` (polled) →
      `..._websocket_scan_duration_microseconds` and `..._scan_processes`:
      what the poll itself cost.

  The poll is `Engram.Telemetry.WebSocketPoller.measure/0`, an O(processes)
  scan, hence the 30s default.

  Cardinality contract: only the bounded tags above. NEVER topic, event,
  user_id, or vault_id.
  """

  use PromEx.Plugin

  alias Engram.PromEx.WebSocket.ChannelMemoryBuckets

  @impl true
  def event_metrics(opts) do
    metric_prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :websocket)
    tags = [:direction, :kind, :topic_prefix]

    Event.build(:engram_websocket_event_metrics, [
      sum(metric_prefix ++ [:frames, :total],
        event_name: [:engram, :websocket, :frame],
        measurement: :count,
        description:
          "WebSocket frames by direction, kind (push/reply/broadcast) and topic prefix.",
        tags: tags
      ),
      sum(metric_prefix ++ [:frame_bytes, :total],
        event_name: [:engram, :websocket, :frame],
        measurement: :bytes,
        description: "WebSocket wire bytes by direction, kind and topic prefix.",
        tags: tags
      )
    ])
  end

  @impl true
  def polling_metrics(opts) do
    metric_prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :websocket)
    poll_rate = Keyword.get(opts, :websocket_poll_rate, 30_000)

    Polling.build(
      :engram_websocket_polling_metrics,
      poll_rate,
      {Engram.Telemetry.WebSocketPoller, :measure, []},
      [
        last_value(metric_prefix ++ [:connections],
          event_name: [:engram, :websocket, :connections],
          measurement: :count,
          description: "Live WebSocket connections (transport processes) by socket.",
          tags: [:socket]
        ),
        last_value(metric_prefix ++ [:channels],
          event_name: [:engram, :websocket, :count],
          measurement: :count,
          description: "Live joined channels by topic prefix, plus \"total\".",
          tags: [:topic_prefix]
        ),
        last_value(metric_prefix ++ [:process, :binary_top, :bytes],
          event_name: [:engram, :websocket, :process_residency],
          measurement: :top_binary_bytes,
          description:
            "Off-heap binary bytes referenced by the single largest process of each type.",
          tags: [:process_type],
          unit: :byte
        ),
        last_value(metric_prefix ++ [:process, :binary, :bytes],
          event_name: [:engram, :websocket, :process_residency],
          measurement: :binary_bytes,
          description:
            "Off-heap binary bytes referenced by all processes of each type (shared binaries count per holder).",
          tags: [:process_type],
          unit: :byte
        ),
        last_value(metric_prefix ++ [:process, :message_queue_top],
          event_name: [:engram, :websocket, :process_residency],
          measurement: :top_message_queue_len,
          description: "Longest mailbox among processes of each type.",
          tags: [:process_type]
        ),
        last_value(metric_prefix ++ [:scan, :duration, :microseconds],
          event_name: [:engram, :websocket, :scan],
          measurement: :duration_us,
          description: "Wall time of the last WebSocket poll (one pass over every process)."
        ),
        last_value(metric_prefix ++ [:scan, :processes],
          event_name: [:engram, :websocket, :scan],
          measurement: :processes,
          description: "Processes the last WebSocket poll read."
        ),
        distribution(metric_prefix ++ [:channel_memory, :bytes],
          event_name: [:engram, :websocket, :socket_bytes],
          measurement: :bytes,
          description:
            "Per-channel-process RAM. A high bucket is a tenant pinning a fat subscription.",
          tags: [:topic_prefix],
          unit: :byte,
          # The calculator is explicit because this is a POLLING metric: PromEx
          # builds a Peep bucket module from `buckets:` for event metrics only,
          # so without it Peep falls back to its exponential default and the
          # configured `le` boundaries never render.
          reporter_options: [
            buckets: ChannelMemoryBuckets.buckets(),
            peep_bucket_calculator: ChannelMemoryBuckets
          ]
        )
      ]
    )
  end
end

defmodule Engram.PromEx.WebSocket.ChannelMemoryBuckets do
  @moduledoc false
  # Peep bucket calculator for the polled channel-memory histogram (see the
  # metric in Engram.PromEx.WebSocket for why it is explicit).
  use Peep.Buckets.Custom,
    buckets: [16_384, 65_536, 262_144, 1_048_576, 4_194_304, 16_777_216, 67_108_864]

  @doc "The boundaries, also passed as `buckets:` for the Core reporter."
  def buckets, do: [16_384, 65_536, 262_144, 1_048_576, 4_194_304, 16_777_216, 67_108_864]
end
