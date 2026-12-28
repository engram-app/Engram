defmodule EngramWeb.TrashControllerTest do
  use EngramWeb.ConnCase, async: true

  alias Engram.{Attachments, Notes}

  setup %{conn: conn} do
    user = insert(:user)
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    # Room for one note. Before any write, so no cached lookup predates it.
    insert(:user_limit_override, user: user, key: "notes_cap", value: %{"v" => 1})
    conn = put_req_header(conn, "authorization", "Bearer #{api_key}")

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

    conn |> delete("/api/notes/Docs/n.md") |> response(200)
    %{conn: conn, user: user, vault: vault, note: note}
  end

  test "lists a note the web app deleted and restores it", %{conn: conn, note: note} do
    body = conn |> get("/api/trash") |> json_response(200)

    assert %{"items" => [item], "retention_days" => days, "next_cursor" => nil} = body
    assert %{"kind" => "note", "path" => "Docs/n.md", "readable" => true} = item
    assert item["id"] == note.id
    {:ok, deleted_at, 0} = DateTime.from_iso8601(item["deleted_at"])
    {:ok, expires_at, 0} = DateTime.from_iso8601(item["expires_at"])
    assert DateTime.diff(expires_at, deleted_at, :day) >= days

    restored = post(conn, "/api/trash/note/#{note.id}/restore")
    assert json_response(restored, 200) == %{"path" => "Docs/n.md"}
    assert %{"items" => []} = conn |> get("/api/trash") |> json_response(200)
    assert %{"content" => "hi"} = conn |> get("/api/notes/Docs/n.md") |> json_response(200)
  end

  test "402 in the shared limit shape at the plan's note limit", ctx do
    {:ok, _} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "live.md", "content" => "x"},
        actor: "api"
      )

    assert %{"reason" => "notes_cap_exceeded", "limit" => 1} =
             ctx.conn |> post("/api/trash/note/#{ctx.note.id}/restore") |> json_response(402)
  end

  test "409 when something else has the path now", ctx do
    {:ok, _} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "Docs/n.md", "content" => "new"},
        actor: "api"
      )

    assert %{"error" => "path_taken"} =
             ctx.conn |> post("/api/trash/note/#{ctx.note.id}/restore") |> json_response(409)
  end

  # A key outage must read as one: without the check every row was listed as
  # damaged and a restore answered 500 (note) or 422 `unreadable` (attachment).
  test "503 dek_unavailable while the user's key cannot load", ctx do
    %{conn: conn, user: user, vault: vault, note: note} = ctx

    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => "a.png",
        "content_base64" => Base.encode64("x")
      })

    :ok = Attachments.delete_attachment(user, vault, "a.png")
    Engram.StalledDekLoad.stall!(user.id)

    replies = [
      get(conn, "/api/trash"),
      post(conn, "/api/trash/note/#{note.id}/restore"),
      post(conn, "/api/trash/attachment/#{att.id}/restore")
    ]

    for reply <- replies do
      assert json_response(reply, 503) == %{"error" => "dek_unavailable"}
    end
  end

  test "503 when the key is lost between the plan and the write, then restores", ctx do
    path = "/api/trash/note/#{ctx.note.id}/restore"
    :ok = Engram.StalledDekLoad.stall_after!(ctx.user.id, ~r/INSERT.*vault_index_states/s)

    assert ctx.conn |> post(path) |> json_response(503) == %{"error" => "dek_unavailable"}

    :ok = Engram.Crypto.DekCache.invalidate(ctx.user.id)
    assert ctx.conn |> post(path) |> json_response(200) == %{"path" => "Docs/n.md"}
  end

  test "503 with a Retry-After while KMS throttles or is down", ctx do
    for error <- [:throttled, :network_error] do
      Engram.FailingKmsLoad.fail!(ctx.user.id, error)
      reply = get(ctx.conn, "/api/trash")

      assert json_response(reply, 503) == %{"error" => "dek_unavailable"}
      assert get_resp_header(reply, "retry-after") == ["30"]
    end
  end

  test "500 when KMS refuses the user's key", ctx do
    for error <- [:access_denied, :key_not_found, :context_mismatch] do
      Engram.FailingKmsLoad.fail!(ctx.user.id, error)
      reply = get(ctx.conn, "/api/trash")

      assert json_response(reply, 500) == %{"error" => "internal"}
    end
  end

  test "404 for an unknown item, kind or malformed id; 400 for a bad cursor", ctx do
    %{conn: conn, note: note} = ctx

    for path <- ["note/#{Ecto.UUID.generate()}", "folder/#{note.id}", "note/nope"] do
      assert %{"error" => "not_found"} =
               conn |> post("/api/trash/#{path}/restore") |> json_response(404)
    end

    assert %{"error" => "invalid_cursor"} =
             conn |> get("/api/trash?cursor=nope") |> json_response(400)
  end
end
