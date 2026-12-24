defmodule Engram.PromEx.Mcp do
  @moduledoc """
  PromEx plugin for the MCP layer (`EngramWeb.McpController`).

  Subscribes to:

    * `[:engram, :mcp, :tool, :stop]` — `%{duration: native,
      result_bytes: integer}`, metadata `%{tool: atom, status: :ok |
      :error | :invalid_args, code: String.t()}`. `:invalid_args` covers a call rejected at
      the JSON-RPC dispatch layer before any handler ran (missing/wrong-type
      arguments — see `EngramWeb.McpController.validate_tool_args/2`).

  Metrics:

    * `engram_prom_ex_mcp_tool_duration_milliseconds` — distribution
      tagged by `:tool` + `:status`.
    * `engram_prom_ex_mcp_tool_total` — counter for per-tool error rate.
    * `engram_prom_ex_mcp_tool_result_bytes` — distribution measuring
      response payload size; useful for capacity planning (LLM context
      consumption).

  Also subscribes to `[:engram, :mcp, :section_parse, :stop]` (from
  `Engram.MCP.ParseGate`), metadata `%{outcome: :ok | :too_complex | :busy |
  :timeout | :deadline | :error | :abandoned}`, for
  `engram_prom_ex_mcp_section_parse_total`, tagged by `:outcome` only.

  And to `[:engram, :attachments, :import_host_refused]` (from
  `Engram.Attachments.RemoteFetch.report_refused_hosts/2`), for
  `engram_prom_ex_mcp_import_host_refused_total`: `import_chat_files` files
  whose host is not one of ChatGPT's file servers, tagged by `:reason` only
  (`:host_not_allowed | :owner_refused | :owner_unchecked`). The host is in
  the `chat_file_host_refused` log line, never a tag: the caller chooses it.

  Cardinality contract: `:tool` is a closed-set atom (the listed tools plus the
  retired names still dispatched under their own name, see
  `Engram.MCP.Tools.list/0` and `Engram.MCP.Tools.aliases/0`). `:status` is
  `:ok | :error | :invalid_args`. `:code`, on the counter only, is one of
  `Engram.MCP.ToolError.codes/0`, or "none" for a call that worked. NEVER add user_id or args.
  """

  use PromEx.Plugin

  alias Engram.PromEx.Buckets

  @stop_event [:engram, :mcp, :tool, :stop]
  @parse_event [:engram, :mcp, :section_parse, :stop]
  @host_refused_event [:engram, :attachments, :import_host_refused]

  @impl true
  def event_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :mcp)

    Event.build(
      :engram_mcp_event_metrics,
      [
        distribution(
          metric_prefix ++ [:tool, :duration, :milliseconds],
          event_name: @stop_event,
          measurement: :duration,
          description: "MCP tool dispatch latency by tool.",
          reporter_options: Buckets.opts(Engram.PromEx.Mcp.DurationBuckets),
          tags: [:tool, :status],
          unit: {:native, :millisecond}
        ),
        counter(
          metric_prefix ++ [:tool, :total],
          event_name: @stop_event,
          description: "MCP tool calls by tool, status and error code.",
          tags: [:tool, :status, :code]
        ),
        distribution(
          metric_prefix ++ [:tool, :result_bytes],
          event_name: @stop_event,
          measurement: :result_bytes,
          description: "MCP tool result payload size in bytes (LLM context cost).",
          reporter_options: Buckets.opts(Engram.PromEx.Mcp.ResultBytesBuckets),
          tags: [:tool]
        ),
        counter(
          metric_prefix ++ [:section_parse, :total],
          event_name: @parse_event,
          description: "Section/outline markdown parses by outcome.",
          tags: [:outcome]
        ),
        counter(
          metric_prefix ++ [:import_host_refused, :total],
          event_name: @host_refused_event,
          description: "Chat files refused for their host, by reason.",
          tags: [:reason]
        )
      ]
    )
  end
end

defmodule Engram.PromEx.Mcp.DurationBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [5, 10, 25, 50, 100, 250, 500, 1_000, 5_000]
end

defmodule Engram.PromEx.Mcp.ResultBytesBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [64, 256, 1_024, 4_096, 16_384, 65_536, 262_144]
end
