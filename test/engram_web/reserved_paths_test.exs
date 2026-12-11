defmodule EngramWeb.ReservedPathsTest do
  @moduledoc """
  Every client write path refuses a path whose segment names the vault's
  config dir, a git dir or the trash (in any case), or that is over the size
  caps (`Engram.Notes.PathSanitizer.check/1`). Without this, a note or
  attachment at `.Obsidian/plugins/x/main.js` was stored and synced to every
  device, where a case-insensitive filesystem writes it into the real config.
  """
  use EngramWeb.ConnCase, async: false

  alias Engram.Attachments
  alias Engram.Notes.PathSanitizer

  @reserved [
    ".Obsidian/plugins/engram-vault-sync/main.md",
    ".GIT/config.md",
    ".obsidian/x.md",
    "notes/.Trash/old.md"
  ]

  setup %{conn: conn} do
    user = insert(:user)
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key}")
      |> put_req_header("x-plugin-version", "9.9.9")

    %{conn: conn, user: user, vault: vault}
  end

  defp too_long, do: String.duplicate("a", 200) |> List.duplicate(25) |> Enum.join("/")

  test "POST /api/notes refuses reserved and oversized paths, keeps the rest", %{conn: conn} do
    for path <- @reserved ++ [too_long() <> ".md"] do
      resp = post(conn, "/api/notes", %{path: path, content: "x", mtime: 1.0})
      assert %{"errors" => %{"path" => [_]}} = json_response(resp, 422), path
    end

    resp = post(conn, "/api/notes", %{path: ".github/ci.md", content: "x", mtime: 1.0})
    assert json_response(resp, 200)["note"]["path"] == ".github/ci.md"

    paths = conn |> get("/api/sync/manifest") |> json_response(200) |> Map.get("notes")
    paths = Enum.map(paths, & &1["path"])
    refute Enum.any?(paths, &(PathSanitizer.check(&1) != :ok)), inspect(paths)
  end

  test "POST /api/notes/rename refuses a reserved target", %{conn: conn} do
    resp = post(conn, "/api/notes", %{path: "a.md", content: "x", mtime: 1.0})
    assert json_response(resp, 200)

    resp = post(conn, "/api/notes/rename", %{old_path: "a.md", new_path: ".GIT/a.md"})
    assert json_response(resp, 422) == %{"error" => "invalid_path"}
  end

  test "POST /api/folders refuses a reserved folder", %{conn: conn} do
    resp = post(conn, "/api/folders", %{folder: ".Obsidian/plugins"})
    assert json_response(resp, 422)

    resp = post(conn, "/api/folders/batch", %{folders: [".GIT", "ok"]})
    body = json_response(resp, 201)
    assert body["rejected"] == [".GIT"]
  end

  test "POST /api/notes/batch-move refuses a reserved target folder", %{conn: conn} do
    %{"note" => %{"id" => id}} =
      conn |> post("/api/notes", %{path: "m.md", content: "x", mtime: 1.0}) |> json_response(200)

    resp =
      conn
      |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
      |> post("/api/notes/batch-move", %{ids: [id], target_folder: ".Obsidian"})

    assert json_response(resp, 422) == %{"error" => "invalid_path"}
  end

  test "POST /api/attachments refuses reserved paths", %{conn: conn} do
    for path <- [".Obsidian/plugins/x/main.js", ".GIT/config", ".trash/a.png"] do
      resp =
        post(conn, "/api/attachments", %{path: path, content_base64: Base.encode64("x")})

      assert json_response(resp, 422) == %{"error" => "invalid_path"}, path
    end
  end

  test "the attachment context refuses them too (MCP and jobs share it)", %{
    user: user,
    vault: vault
  } do
    assert {:error, :invalid_path} =
             Attachments.upsert_attachment(user, vault, %{
               "path" => ".GIT/config",
               "content_base64" => Base.encode64("x"),
               "mtime" => 1.0
             })
  end

  test "POST /api/attachments/rename refuses a reserved target", %{
    conn: conn,
    user: user,
    vault: vault
  } do
    {:ok, _} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => "a.png",
        "content_base64" => Base.encode64("D"),
        "mime_type" => "image/png",
        "mtime" => 1.0
      })

    resp =
      post(conn, "/api/attachments/rename", %{old_path: "a.png", new_path: ".Obsidian/a.png"})

    assert json_response(resp, 422) == %{"error" => "invalid_path"}
  end
end
