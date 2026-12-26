defmodule EngramWeb.McpBulkPropertiesTest do
  @moduledoc "`update_frontmatter` over many notes: a preview, then the change (`Engram.MCP.BulkProperties`)."
  use EngramWeb.ConnCase, async: false

  alias Engram.MCP.BulkProperties
  alias Engram.MCP.Handlers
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
    # A client may show its model the structured half only.
    assert reply["next"] =~ "Nothing is written yet. Show the user these changes"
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
          {%{"paths" => "a.md", "set" => %{"a" => 1}}, "argument(s): paths"},
          {%{"paths" => ["a.md", 3], "set" => %{"a" => 1}}, "argument(s): paths"},
          {%{"paths" => ["a.md"], "path" => "b.md", "set" => %{"a" => 1}}, "leave out path"},
          {%{"paths" => ["a.md"]}, "Name a property"},
          {%{"paths" => ["a.md"], "set" => Map.new(1..11, &{"k#{&1}", 1})}, "at most 10"}
        ] do
      assert {:error, text, _} = call(ctx, args)
      assert text =~ says
    end
  end

  test "a blank property that goes or comes is shown as that", ctx do
    note(ctx, "blank.md", "---\ndue:\nstatus: draft\n---\nA")
    {:ok, text, reply} = call(ctx, %{"paths" => ["blank.md"], "unset" => ["due"]})
    assert text =~ "due: (blank) -> (none)"
    assert [%{"before" => %{"due" => nil}, "after" => gone}] = reply["results"]
    refute Map.has_key?(gone, "due")

    {:ok, text, reply} = call(ctx, %{"paths" => ["b.md"], "set" => %{"due" => nil}})
    assert text =~ "due: (none) -> (blank)"
    assert [%{"before" => none, "after" => %{"due" => nil}}] = reply["results"]
    refute Map.has_key?(none, "due")
  end

  test "null for paths and preview_id is an edit of one note", ctx do
    args = %{"path" => "a.md", "set" => %{"status" => "done"}}
    assert {:ok, _, _} = call(ctx, Map.merge(args, %{"paths" => nil, "preview_id" => nil}))
    assert text_of(ctx, "a.md") =~ "status: done"
  end

  for flag <- [true, false] do
    test "a preview_id without paths writes nothing, flag #{flag}", ctx do
      Engram.ServiceConfig.put_override(:mcp_bulk_properties, unquote(flag))
      args = %{"path" => "a.md", "set" => %{"status" => "done"}, "preview_id" => "stale"}
      assert {:error, text, _} = call(ctx, args)
      assert text =~ "preview_id"
      assert text_of(ctx, "a.md") =~ "status: draft"
    end
  end

  test "both halves of the reply fit a client, and what did not is named", ctx do
    links = for i <- 1..40, do: "https://example.com/source/#{i}/a-longer-page-name"
    paths = for i <- 1..20, do: "n#{i}.md"
    for p <- paths, do: note(ctx, p, "---\nsources: #{Jason.encode!(links)}\n---\nx")
    args = %{"paths" => paths, "add" => %{"sources" => ["https://example.com/new"]}}
    {:ok, text, reply} = call(ctx, args)
    assert String.length(text) < 50_000
    assert String.length(Jason.encode!(reply)) < 50_000

    assert text =~
             "- n20.md: cannot change, too long to show with the others; change it alone, with path"

    {:ok, _, done} = call(ctx, Map.put(args, "preview_id", reply["preview_id"]))
    assert String.length(Jason.encode!(done)) < 50_000
    assert text_of(ctx, "n1.md") =~ "example.com/new"
    refute text_of(ctx, "n20.md") =~ "example.com/new"
  end

  test "a value too long for so many notes is refused before any is read", ctx do
    args = %{"paths" => @paths, "set" => %{"k" => String.duplicate("x", 20_000)}}
    assert {:error, text, _} = call(ctx, args)
    assert text =~ "too long for 3 notes"
  end

  test "a note whose write crashed keeps its old value in the reply", ctx do
    ops = %{set: %{"status" => "new"}, unset: [], add: %{}, remove: %{}}
    args = %{"paths" => ["a.md", "b.md"]}
    {:ok, _, %{"preview_id" => id}} = BulkProperties.run(ctx.user, ctx.vault, args, ops, nil)

    write = fn path, hash ->
      one = %{"path" => path, "base_hash" => hash, "set" => ops.set}
      reply = Handlers.handle("update_frontmatter", ctx.user, ctx.vault, one)
      if path == "b.md", do: raise("after its commit"), else: reply
    end

    args = Map.put(args, "preview_id", id)
    {:ok, _, %{"results" => results}} = BulkProperties.run(ctx.user, ctx.vault, args, ops, write)
    assert text_of(ctx, "b.md") =~ "status: new"
    assert %{"ok" => false, "before" => %{"status" => "done"}} = List.last(results)
  end

  test "a canvas and a base have no properties, many at once or one", ctx do
    note(ctx, "c.canvas", ~s({"nodes":[],"edges":[]}))
    for path <- ~w(d.base U.BASE), do: note(ctx, path, "views: []")
    set = %{"status" => "x"}

    for path <- ~w(c.canvas d.base U.BASE) do
      before = text_of(ctx, path)
      assert {:error, text, _} = call(ctx, %{"paths" => [path], "set" => set})
      assert text =~ "it has no properties"
      assert {:error, text, _} = call(ctx, %{"path" => path, "set" => set})
      assert text =~ "This file has no properties"
      assert text_of(ctx, path) == before
    end
  end

  test "with the flag off paths is refused and the tool list is the old one", ctx do
    on = Tools.wire_list()
    Engram.ServiceConfig.put_override(:mcp_bulk_properties, false)
    off = Tools.wire_list()
    assert {:error, text, _} = call(ctx, @set)
    assert text =~ ~s(Unknown argument "paths")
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
