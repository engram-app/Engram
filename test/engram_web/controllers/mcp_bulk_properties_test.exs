defmodule EngramWeb.McpBulkPropertiesTest do
  @moduledoc "`update_frontmatter` over many notes: a preview, then the change (`Engram.MCP.BulkProperties`)."
  use EngramWeb.ConnCase, async: false

  alias Engram.MCP.Tools
  alias Engram.Notes

  setup do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Main", Ecto.UUID.generate())
    {:ok, key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)
    Engram.ServiceConfig.put_override(:mcp_bulk_properties, true)
    ctx = %{user: user, vault: vault, key: key}
    note(ctx, "a.md", "---\nstatus: draft\nowner: Ana\n---\nBody A")
    note(ctx, "b.md", "---\nstatus: done\n---\nBody B")
    note(ctx, "c.md", "Body C")
    ctx
  end

  defp note(ctx, path, content) do
    {:ok, _} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )
  end

  defp text_of(ctx, path) do
    {:ok, note} = Notes.get_note(ctx.user, ctx.vault, path)
    note.content
  end

  defp call(ctx, args) do
    result =
      build_conn()
      |> put_req_header("authorization", "Bearer #{ctx.key}")
      |> call_tool("update_frontmatter", Map.put(args, "vault_id", ctx.vault.id))
      |> json_response(200)
      |> Map.fetch!("result")

    text = Enum.map_join(result["content"], "\n", & &1["text"])
    {if(result["isError"], do: :error, else: :ok), text, result["structuredContent"]}
  end

  @paths ~w(a.md b.md c.md)
  @set %{"paths" => @paths, "set" => %{"status" => "done"}}

  test "the first call shows the change and writes nothing", ctx do
    before = Enum.map(@paths, &text_of(ctx, &1))
    assert {:ok, text, reply} = call(ctx, @set)
    assert Enum.map(@paths, &text_of(ctx, &1)) == before

    assert text =~ "Nothing is written yet. This would change 2 of 3 notes"
    assert text =~ "- a.md: status: draft -> done"
    assert text =~ "- b.md: no change"
    assert text =~ "- c.md: status: (none) -> done"
    assert text =~ reply["preview_id"]
    [a | _] = reply["results"]

    assert a == %{
             "path" => "a.md",
             "before" => %{"status" => "draft"},
             "after" => %{"status" => "done"}
           }
  end

  test "the preview's id applies it, and the reply keeps the old values", ctx do
    {:ok, _, %{"preview_id" => id}} = call(ctx, @set)
    assert {:ok, text, reply} = call(ctx, Map.put(@set, "preview_id", id))

    assert text_of(ctx, "a.md") == "---\nstatus: done\nowner: Ana\n---\nBody A"
    assert text_of(ctx, "b.md") == "---\nstatus: done\n---\nBody B"
    assert text_of(ctx, "c.md") =~ "status: done"
    assert text_of(ctx, "c.md") =~ "Body C"
    assert text =~ "Changed a.md: status: draft -> done"
    assert %{"ok" => true, "before" => %{"status" => "draft"}} = hd(reply["results"])
    refute Map.has_key?(reply, "preview_id")
  end

  test "a note edited since the preview: nothing is written, a new preview comes back", ctx do
    {:ok, _, %{"preview_id" => id}} = call(ctx, @set)
    note(ctx, "c.md", "---\nstatus: hold\n---\nBody C, edited")

    assert {:ok, text, %{"preview_id" => newer}} = call(ctx, Map.put(@set, "preview_id", id))
    assert text =~ "no longer fits"
    assert text =~ "- c.md: status: hold -> done"
    assert newer != id
    assert text_of(ctx, "a.md") =~ "status: draft"
    assert text_of(ctx, "c.md") =~ "status: hold"
  end

  test "an id is good for its own change and notes alone", ctx do
    {:ok, _, %{"preview_id" => id}} = call(ctx, @set)

    for other <- [
          %{@set | "set" => %{"status" => "archived"}},
          %{@set | "paths" => ["a.md"]},
          Map.put(@set, "unset", ["owner"])
        ] do
      assert {:ok, text, _} = call(ctx, Map.put(other, "preview_id", id))
      assert text =~ "Nothing is written yet"
    end

    assert text_of(ctx, "a.md") =~ "status: draft"
  end

  test "an edit between the check and a write fails that note alone", ctx do
    alias Engram.MCP.BulkProperties
    ops = %{set: %{"status" => "done"}, unset: [], add: %{}, remove: %{}}
    args = %{"paths" => @paths}
    never = fn _path, _hash -> flunk("a preview writes nothing") end
    {:ok, _, %{"preview_id" => id}} = BulkProperties.run(ctx.user, ctx.vault, args, ops, never)

    write = fn path, hash ->
      if path == "a.md", do: note(ctx, "a.md", "---\nstatus: hold\n---\nNewer")
      one = %{"path" => path, "base_hash" => hash, "set" => ops.set}
      Engram.MCP.Handlers.handle("update_frontmatter", ctx.user, ctx.vault, one)
    end

    args = Map.put(args, "preview_id", id)

    assert {:ok, _, %{"results" => results}} =
             BulkProperties.run(ctx.user, ctx.vault, args, ops, write)

    assert %{"ok" => false} = Enum.find(results, &(&1["path"] == "a.md"))
    assert %{"ok" => true} = Enum.find(results, &(&1["path"] == "c.md"))
    assert text_of(ctx, "a.md") == "---\nstatus: hold\n---\nNewer"
  end

  test "a missing note and one that cannot be read as properties do not stop the others", ctx do
    note(ctx, "bad.md", "---\n: [\n---\nx")
    args = %{@set | "paths" => ["a.md", "nope.md", "bad.md"]}
    assert {:ok, text, %{"preview_id" => id}} = call(ctx, args)
    assert text =~ "change 1 of 3 notes"
    assert text =~ "- nope.md: cannot change, there is no note here"
    assert text =~ "- bad.md: cannot change"

    assert {:ok, _, %{"results" => results}} = call(ctx, Map.put(args, "preview_id", id))
    assert Enum.count(results, & &1["ok"]) == 1
    assert text_of(ctx, "bad.md") == "---\n: [\n---\nx"
  end

  test "another vault's note is not there", ctx do
    insert(:user_limit_override, user: ctx.user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, other, _} = Engram.Vaults.register_vault(ctx.user, "Two", Ecto.UUID.generate())
    note(%{ctx | vault: other}, "two.md", "---\nstatus: draft\n---\nx")
    assert {:error, text, _} = call(ctx, %{@set | "paths" => ["two.md"]})
    assert text =~ "no note here"
  end

  test "lists take add and remove; a repeat has nothing left to do", ctx do
    args = %{"paths" => ["a.md", "c.md"], "add" => %{"tags" => ["tax"]}}
    {:ok, _, %{"preview_id" => id}} = call(ctx, args)
    {:ok, _, _} = call(ctx, Map.put(args, "preview_id", id))
    assert text_of(ctx, "a.md") =~ "tax"

    assert {:ok, text, reply} = call(ctx, args)
    assert text =~ "Nothing to change"
    refute Map.has_key?(reply, "preview_id")
  end

  test "bad arguments", ctx do
    for {args, says} <- [
          {%{"paths" => [], "set" => %{"a" => 1}}, "1 to 20"},
          {%{"paths" => Enum.map(1..21, &"n#{&1}.md"), "set" => %{"a" => 1}}, "1 to 20"},
          {%{"paths" => "a.md", "set" => %{"a" => 1}}, "1 to 20"},
          {%{"paths" => ["a.md", 3], "set" => %{"a" => 1}}, "list of paths"},
          {%{"paths" => ["a.md"], "path" => "b.md", "set" => %{"a" => 1}}, "leave out path"},
          {%{"paths" => ["a.md"]}, "Name a property"},
          {%{"paths" => ["a.md"], "set" => Map.new(1..11, &{"k#{&1}", 1})}, "at most 10"}
        ] do
      assert {:error, text, _} = call(ctx, args)
      assert text =~ says
    end
  end

  test "with the flag off paths is refused and the tool list is the old one", ctx do
    on = Tools.wire_list()
    Engram.ServiceConfig.put_override(:mcp_bulk_properties, false)
    off = Tools.wire_list()
    assert {:error, text, _} = call(ctx, @set)
    assert text =~ "Pass one path"
    assert text_of(ctx, "a.md") =~ "status: draft"

    refute inspect(off, limit: :infinity, printable_limit: :infinity) =~ "preview_id"
    changed = for {a, b} <- Enum.zip(on, off), a != b, do: a["name"]
    assert changed == ["update_frontmatter"]
  end

  test "the tool list stays in its budget with both flags on" do
    Engram.ServiceConfig.put_override(:mcp_vault_index, true)
    tools = Tools.wire_list()

    text =
      Enum.sum_by(
        tools,
        &(String.length(&1["description"]) + String.length(Jason.encode!(&1["inputSchema"])))
      )

    assert text <= 12_000
    assert Enum.sum_by(tools, &String.length(Jason.encode!(&1["outputSchema"] || %{}))) <= 10_500
  end
end
