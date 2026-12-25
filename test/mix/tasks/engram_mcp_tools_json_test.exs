defmodule Mix.Tasks.Engram.Mcp.ToolsJsonTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "writes the tools/list payload to the given path", %{tmp_dir: dir} do
    path = Path.join(dir, "tools.json")
    Mix.Tasks.Engram.Mcp.ToolsJson.run([path])

    decoded = path |> File.read!() |> Jason.decode!()
    assert decoded["tools"] == Engram.MCP.Tools.wire_list() |> Jason.encode!() |> Jason.decode!()
    assert File.read!(path) |> String.ends_with?("\n")

    # The public tools page is generated from these.
    assert Enum.map(decoded["docs"]["errors"], & &1["code"]) ==
             Enum.map(Engram.MCP.ToolError.codes(), &Atom.to_string/1)

    limits = decoded["docs"]["limits"]
    assert limits["page_bytes"] == Engram.MCP.Page.max_bytes()
    assert limits["plans"]["free"]["trash_retention_days"] == 7
    assert limits["plans"]["pro"]["trash_retention_days"] == Engram.Trash.days()
    assert limits["plans"]["pro"]["interactions_per_day"] == nil
  end
end
