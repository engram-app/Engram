defmodule EngramWeb.McpGetNotesFormatTest do
  use EngramWeb.ConnCase, async: true

  alias Engram.MCP.Tools

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Format Vault", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    # Stored frontmatter is normalised to block lists; write it in that form so
    # the body read back is byte-identical to what was written.
    body = "---\ntags:\n  - alpha\n---\n# Heading\n\nSome distinctive body text.\n"

    {:ok, _} =
      Engram.Notes.upsert_note(
        user,
        vault,
        %{"path" => "Fmt/A.md", "content" => body, "mtime" => 1.0},
        actor: "api"
      )

    {:ok, _} =
      Engram.Notes.upsert_note(
        user,
        vault,
        %{"path" => "Fmt/B.md", "content" => "[[A]] plain note\n", "mtime" => 1.0},
        actor: "api"
      )

    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), body: body}
  end

  defp result(conn, args) do
    conn |> call_tool("get_notes", args) |> json_response(200) |> Map.fetch!("result")
  end

  test "the default sends each body once, in the text block", %{conn: conn, body: body} do
    r = result(conn, %{"paths" => ["Fmt/A.md"]})
    assert [%{"text" => text}] = r["content"]
    assert text =~ body
    refute inspect(r["structuredContent"]) =~ "distinctive body text"
    assert r == result(conn, %{"paths" => ["Fmt/A.md"], "format" => "text"})
  end

  test "format both carries both halves", %{conn: conn, body: body} do
    r = result(conn, %{"paths" => ["Fmt/A.md"], "format" => "both"})
    assert [%{"text" => text}] = r["content"]
    assert text =~ body
    assert [%{"content" => ^body}] = r["structuredContent"]["notes"]
  end

  # get_notes advertises an outputSchema, and an MCP client (the official TS
  # SDK's callTool) throws when such a tool succeeds without structuredContent.
  # So `text` keeps structuredContent, minus the note bodies.
  test "format text keeps a body-free structuredContent that matches outputSchema",
       %{conn: conn} do
    r = result(conn, %{"paths" => ["Fmt/A.md", "Fmt/Missing.md"], "format" => "text"})
    {:ok, tool_def} = Tools.get("get_notes")

    assert %{"notes" => [found, missing]} = structured = r["structuredContent"]
    assert {:ok, _} = JSV.validate(structured, JSV.build!(tool_def.outputSchema))
    refute Map.has_key?(found, "content")
    assert %{"path" => "Fmt/A.md", "found" => true, "content_hash" => "" <> _} = found
    assert %{"path" => "Fmt/Missing.md", "found" => false} = missing
  end

  test "format text carries each body once and the text holds the whole payload",
       %{conn: conn, body: body} do
    both =
      result(conn, %{
        "paths" => ["Fmt/A.md", "Fmt/Missing.md"],
        "include_links" => true,
        "format" => "both"
      })

    r =
      result(conn, %{
        "paths" => ["Fmt/A.md", "Fmt/Missing.md"],
        "include_links" => true,
        "format" => "text"
      })

    refute Enum.any?(r["structuredContent"]["notes"], &Map.has_key?(&1, "content"))
    assert r["isError"] == false
    assert [%{"text" => text}] = r["content"]
    assert text == hd(both["content"])["text"]
    assert text =~ body

    [found, missing] = both["structuredContent"]["notes"]
    for key <- ["path", "folder", "content_hash"], do: assert(text =~ found[key])
    assert text =~ "Not found" or text =~ "not found"
    assert missing["path"] == "Fmt/Missing.md"
    assert text =~ missing["path"]
  end

  test "format json sends the payload and a short text", %{conn: conn} do
    both = result(conn, %{"paths" => ["Fmt/A.md"], "format" => "both"})
    r = result(conn, %{"paths" => ["Fmt/A.md"], "format" => "json"})

    assert r["structuredContent"] == both["structuredContent"]
    assert [%{"text" => stub}] = r["content"]
    assert byte_size(stub) < 100
  end

  test "an unknown format is a tool error, not a reply", %{conn: conn} do
    r = result(conn, %{"paths" => ["Fmt/A.md"], "format" => "xml"})
    assert r["isError"] == true
  end

  test "outline reads honour format text", %{conn: conn} do
    r = result(conn, %{"paths" => ["Fmt/A.md"], "outline" => true, "format" => "text"})
    assert [%{"path" => "Fmt/A.md", "found" => true}] = r["structuredContent"]["notes"]
    refute Map.has_key?(hd(r["structuredContent"]["notes"]), "outline")
    assert hd(r["content"])["text"] =~ "Heading"
  end

  test "the tool lists format, with text as the default" do
    [t] = Enum.filter(Tools.wire_list(), &(&1["name"] == "get_notes"))

    assert %{"enum" => ["both", "text", "json"], "default" => "text"} =
             t["inputSchema"]["properties"]["format"]

    assert t["description"] =~ ~s(format: "json")
    refute "format" in (t["inputSchema"]["required"] || [])
  end
end
