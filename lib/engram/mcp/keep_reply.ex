defmodule Engram.MCP.KeepReply do
  @moduledoc """
  Adds something to a tool's reply without ever losing it. The tool has done
  its work by then: an error in the extra would make an agent repeat a save.
  """

  alias Engram.Logger.Metadata

  require Logger

  @doc "What `fun` gives, or `reply` when it gives nil or fails. `message` is the log line."
  @spec run(reply, String.t(), String.t(), (-> reply | nil)) :: reply when reply: term()
  def run(reply, tool, message, fun) do
    fun.() || reply
  catch
    # An exit too: a timed-out key load.
    _kind, reason ->
      Logger.error(
        message,
        Metadata.with_category(:error, :http,
          tool: tool,
          reason_label: Engram.Telemetry.error_kind(reason)
        )
      )

      reply
  end
end
