defmodule Mix.Tasks.Engram.Mcp.ToolsJson do
  @shortdoc "Writes the MCP tools/list and prompts/list payloads to mcp-tools.json"

  @moduledoc """
  Snapshots the exact `tools/list` payload (`Engram.MCP.Tools.wire_list/0`)
  so CI can lint it with TDQS without starting the app or a database. The
  `prompts/list` payload and the resource template ride along so the LobeHub publish workflow can build
  its manifest from the tagged commit.

  `docs` holds what the public tools page needs beside the tools: the error
  codes and the limits. `sync-openapi-to-marketing.yml` sends this file to
  engram-marketing once a release containing it is live in prod, which
  generates the page from it.

  Usage: `mix engram.mcp.tools_json [path]` (default `mcp-tools.json`).
  Regenerate and commit whenever a tool definition changes; CI fails when the
  committed file is stale.

  `mix engram.mcp.tools_json --evals [path]` writes the list the skill evals
  give the AI (default `evals/skills/tools.json`): what prod lists, so with
  `mcp_vault_index` on.
  """

  use Mix.Task

  alias Engram.Billing.LimitKeys
  alias Engram.MCP.Page

  @default_path "mcp-tools.json"
  @plan_limits ~w(interactions_per_day ai_searches_per_day mcp_tool_calls_per_min
    api_rps_cap trash_retention_days)a

  @impl Mix.Task
  def run(["--evals" | argv]) do
    Mix.Task.run("compile")
    Application.put_env(:engram, :mcp_vault_index, true)
    path = List.first(argv) || "evals/skills/tools.json"
    File.write!(path, Engram.Json.encode!(eval_tools(), pretty: true) <> "\n")
    Mix.shell().info("wrote #{path}")
  end

  def run(argv) do
    Mix.Task.run("compile")
    path = List.first(argv) || @default_path

    json =
      Engram.Json.encode!(
        %{
          "tools" => Engram.MCP.Tools.wire_list(&(not Engram.MCP.Tools.dark?(&1))),
          "prompts" => Engram.MCP.Prompts.wire_list(),
          "resources" => [Engram.MCP.Resources.template()],
          "docs" => string_keys(%{errors: Engram.MCP.ToolError.docs(), limits: limits()})
        },
        pretty: true
      )

    File.write!(path, json <> "\n")
    Mix.shell().info("wrote #{path}")
  end

  @doc "What a model reads of each tool, as listed right now."
  @spec eval_tools() :: [map()]
  def eval_tools do
    for tool <- Engram.MCP.Tools.wire_list(),
        do: Map.take(tool, ~w(name title description inputSchema annotations))
  end

  # Atom keys come out in another order on another VM, which fails CI's check
  # that the committed file is fresh. String keys are sorted.
  defp string_keys(docs), do: docs |> Engram.Json.encode!() |> Engram.Json.decode!()

  # `null` = no limit.
  defp limits do
    %{
      "page_bytes" => Page.max_bytes(),
      "page_bytes_with_links" => Page.max_bytes_with_links(),
      "note_bytes" => Engram.Notes.max_note_bytes(),
      "feedback_per_hour" => Engram.Feedback.hourly_limits(),
      "plans" =>
        Map.new([:free, :starter, :pro], fn tier ->
          {tier, Map.new(@plan_limits, &{&1, LimitKeys.default_for(&1, tier)})}
        end)
    }
  end
end
