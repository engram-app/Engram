defmodule Engram.MCP.ToolsBudgetTest do
  @moduledoc """
  What the tool list costs every chat that loads it. Descriptions and input
  schemas are what a model reads; about four characters make a token.

  Over the limit? Shorten text before raising it. Output schemas have their
  own limit so text cannot move there unnoticed.
  """
  use ExUnit.Case, async: true

  alias Engram.MCP.Tools

  @model_text 12_000
  @output_schemas 10_500

  # import_chat_files is listed for ChatGPT's file picker and keeps OpenAI's
  # exact schema (#3082). setup_index is listed only with `mcp_vault_index` on,
  # which shortens other text: `McpBulkPropertiesTest` counts that list.
  @not_counted ~w(import_chat_files setup_index)

  # Flagged tools are counted: prod lists them.
  defp tools, do: Tools.wire_list(&(&1 not in @not_counted))

  test "descriptions and input schemas fit the budget" do
    sizes =
      for t <- tools(),
          do: {t["name"], String.length(t["description"]) + json_size(t["inputSchema"])}

    total = sizes |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    assert total <= @model_text,
           "#{total} characters: #{inspect(Enum.sort_by(sizes, &(-elem(&1, 1))))}"
  end

  test "output schemas fit their own budget" do
    total = for(%{"outputSchema" => schema} <- tools(), do: json_size(schema)) |> Enum.sum()
    assert total <= @output_schemas, "#{total} characters"
  end

  defp json_size(value), do: value |> Jason.encode!() |> String.length()
end
