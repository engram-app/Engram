defmodule Engram.MCP.VaultIndexPlanTest do
  @moduledoc """
  `VaultIndex.folders/2` finds every `_index.md` of a vault by one range of
  `notes_name_key_live`, as prod runs it (engram_app, under RLS): never a walk
  of the vault's notes.
  """
  use Engram.DataCase, async: false

  alias Engram.MCP.VaultIndex
  alias Engram.{Notes, QueryPlan, QueryRecorder}

  test "reads the name index by range" do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())

    for path <- ["_index.md", "A/_Index.md"] ++ for(i <- 1..60, do: "B/n#{i}.md") do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => path, "content" => "x", "mtime" => 1.0},
          actor: "api"
        )
    end

    assert Enum.sort(VaultIndex.folders(user, vault)) == ["", "A"]

    QueryPlan.fresh!("notes")
    me = self()
    {_, queries} = QueryRecorder.record(fn -> VaultIndex.folders(user, vault) end)
    [{sql, params}] = for %{sql: s, params: p, pid: ^me} <- queries, s =~ "BETWEEN", do: {s, p}
    plan = QueryPlan.rls_plans(user.id, sql, params).custom
    assert plan =~ ~r/Index Cond: .*name_key/, plan
  end
end
