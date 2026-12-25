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

    # The same bytes on every VM, or CI's freshness check fails at random.
    ordered = path |> File.read!() |> Jason.decode!(objects: :ordered_objects)
    keys = fn object -> Enum.map(object.values, &elem(&1, 0)) end

    for object <- [
          hd(ordered["docs"]["errors"]),
          ordered["docs"]["limits"]["plans"],
          ordered["docs"]["limits"]["plans"]["free"]
        ],
        do: assert(keys.(object) == Enum.sort(keys.(object)))

    errors = Map.new(decoded["docs"]["errors"], &{&1["code"], &1})
    refute errors["note_state_drift"]["action"] =~ "Try again"
    assert errors["version_conflict"]["meaning"] =~ "base_hash"
    # The docs site's lint refuses an em dash, which would block the sync PR.
    refute Jason.encode!(decoded["docs"]) =~ "\u2014"

    limits = decoded["docs"]["limits"]
    assert limits["page_bytes"] == Engram.MCP.Page.max_bytes()
    assert limits["plans"]["free"]["trash_retention_days"] == 7
    assert limits["plans"]["pro"]["trash_retention_days"] == Engram.Trash.days()
    assert limits["plans"]["pro"]["interactions_per_day"] == nil
  end
end
