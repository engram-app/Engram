defmodule EngramWeb.McpOldClientTest do
  @moduledoc """
  A client keeps the tool list it read when it connected. The official SDK's
  `callTool` (Claude Code has the same check) refuses a successful reply that
  has no structuredContent, or one that does not match, when that list declares
  an outputSchema. So every tool a released version listed has to keep
  answering, under its name and with its shape, until its clients are gone.
  """
  use EngramWeb.ConnCase, async: true

  alias Engram.Test.GoldenFixture

  # `mcp-tools.json` at the 0.125.0 tag.
  @listed_then "test/support/fixtures/mcp_tools_0_125_0.json"

  # One needs a search index, one sends outside; both have their own tests.
  @not_run ~w(suggest_folder send_feedback)

  setup_all do
    %{"tools" => tools} = GoldenFixture.read!(@listed_then)
    %{tools: Map.new(tools, &{&1["name"], &1})}
  end

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Old Vault", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    for path <- ["A.md", "Dir/B.md", "Dir/C.md", "Gone/D.md"] do
      text = "---\ntags:\n  - alpha\n---\n# Heading\n\n[[B]] text\n"
      note = %{"path" => path, "content" => text, "mtime" => 1.0}
      {:ok, _} = Engram.Notes.upsert_note(user, vault, note, actor: "api")
    end

    for path <- ["pic.png", "old.png"] do
      {:ok, _} = Engram.Attachments.upsert_attachment(user, vault, %{path: path, content: "x"})
    end

    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}")}
  end

  # The reply as that client takes it: refused unless it fits the old schema.
  defp old_call(%{conn: conn, tools: tools}, name, args) do
    r = conn |> recycle() |> call_tool(name, args) |> json_response(200) |> Map.fetch!("result")
    assert r["isError"] == false, "#{name}: #{inspect(r["content"])}"

    schema = JSV.build!(tools[name]["outputSchema"])
    assert {:ok, _} = JSV.validate(r["structuredContent"], schema), "#{name}: #{inspect(r)}"
    r["structuredContent"]
  end

  test "every tool 0.125.0 listed answers with the shape it had", ctx do
    calls = [
      {"list_vaults", %{}},
      {"search_notes", %{}},
      {"list_tags", %{}},
      {"list_fields", %{}},
      {"list_folder", %{"folder" => "Dir"}},
      {"create_folder", %{"folder" => "New"}},
      {"create_note", %{"title" => "Made", "content" => "text\n", "suggested_folder" => "New"}},
      {"write_note", %{"path" => "New/W.md", "content" => "text\n"}},
      {"append_to_note", %{"path" => "New/W.md", "text" => "more\n"}},
      {"edit_note",
       %{"path" => "New/W.md", "mode" => "replace_text", "find" => "more", "replace" => "less"}},
      {"rename_note", %{"old_path" => "A.md", "new_path" => "A2.md"}},
      {"rename_folder", %{"old_folder" => "Dir", "new_folder" => "Dir2"}},
      {"move_attachment", %{"old_path" => "pic.png", "new_path" => "Dir2/pic.png"}},
      {"get_attachment_download_target", %{"path" => "Dir2/pic.png"}},
      {"get_attachment_upload_target", %{}},
      {"delete_attachment", %{"path" => "old.png"}},
      {"delete_note", %{"path" => "Dir2/C.md"}},
      {"delete_folder", %{"folder" => "Gone", "recursive" => true}},
      {"get_notes", %{"paths" => ["A2.md", "Missing.md"]}}
    ]

    ran = for {name, args} <- calls, do: {name, old_call(ctx, name, args)}
    %{"delete_op_id" => op_id} = Map.new(ran)["delete_folder"]
    old_call(ctx, "restore_deleted", %{"op_id" => op_id})

    covered = ["restore_deleted" | Enum.map(calls, &elem(&1, 0))] ++ @not_run
    assert Enum.sort(covered) == Enum.sort(Map.keys(ctx.tools))
  end

  test "get_notes carries both halves in every way that client can ask", ctx do
    base = %{"paths" => ["A.md", "Missing.md"]}

    for extra <- [
          %{},
          %{"format" => "both"},
          %{"format" => "text"},
          %{"include_links" => true}
        ] do
      assert %{"notes" => [%{"content" => "---" <> _}, %{"found" => false}]} =
               old_call(ctx, "get_notes", Map.merge(base, extra))
    end

    old_call(ctx, "get_notes", Map.put(base, "format", "json"))
    old_call(ctx, "get_notes", Map.put(base, "outline", true))
    old_call(ctx, "get_notes", %{"paths" => ["A.md"], "section" => "Heading"})
  end

  test "get_notes in parts still fits the old schema", ctx do
    line = "a line of a long note\n"
    long = String.duplicate(line, div(Engram.MCP.Page.max_bytes() * 2, byte_size(line)))
    old_call(ctx, "write_note", %{"path" => "Long.md", "content" => long})

    first = old_call(ctx, "get_notes", %{"paths" => ["Long.md"]})
    assert is_binary(first["next_cursor"])
    args = %{"paths" => ["Long.md"], "cursor" => first["next_cursor"]}
    assert %{"notes" => [%{"partial" => true}]} = old_call(ctx, "get_notes", args)
  end
end
