defmodule EngramWeb.TrashControllerTest do
  # Not async: the erase tests point the vector store at a stub.
  use EngramWeb.ConnCase, async: false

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

  describe "delete forever, web app only" do
    setup ctx do
      bypass = Bypass.open()
      Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
      on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
        conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"result": true}))
      end)

      user = ensure_external_id(ctx.user)
      {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)
      %{web: put_req_header(build_conn(), "authorization", "Bearer #{token}"), bypass: bypass}
    end

    test "erases one item for good", %{web: web, note: note} do
      assert web |> delete("/api/trash/note/#{note.id}") |> response(204) == ""
      assert %{"items" => []} = web |> get("/api/trash") |> json_response(200)
      assert web |> post("/api/trash/note/#{note.id}/restore") |> json_response(404)

      assert web |> delete("/api/trash/note/#{note.id}") |> json_response(404) ==
               %{"error" => "not_found"}
    end

    test "503 and still listed while the search index is down", ctx do
      Bypass.down(ctx.bypass)

      assert ctx.web |> delete("/api/trash/note/#{ctx.note.id}") |> json_response(503) ==
               %{"error" => "not_erased"}

      assert %{"items" => [_]} = ctx.web |> get("/api/trash") |> json_response(200)
      Bypass.up(ctx.bypass)
      assert ctx.web |> delete("/api/trash/note/#{ctx.note.id}") |> response(204)
    end

    test "404 for an unknown item, kind or malformed id, and a live note", ctx do
      {:ok, live} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "live.md", "content" => "x"},
          actor: "api"
        )

      for path <- [
            "note/#{Ecto.UUID.generate()}",
            "folder/#{ctx.note.id}",
            "note/nope",
            "note/#{live.id}"
          ] do
        assert %{"error" => "not_found"} =
                 ctx.web |> delete("/api/trash/#{path}") |> json_response(404)
      end

      assert %{"content" => "x"} = ctx.web |> get("/api/notes/live.md") |> json_response(200)
    end

    test "starts emptying the trash, and the list says so", %{web: web} do
      assert %{"emptying" => false} = web |> get("/api/trash") |> json_response(200)
      assert %{"before" => before} = web |> post("/api/trash/empty") |> json_response(202)
      assert {:ok, _, 0} = DateTime.from_iso8601(before)
      assert %{"emptying" => true} = web |> get("/api/trash") |> json_response(200)
    end

    test "an API key that can restore cannot erase", %{conn: conn, note: note} do
      assert conn |> delete("/api/trash/note/#{note.id}") |> json_response(403)
      assert conn |> post("/api/trash/empty") |> json_response(403)

      assert %{"items" => [_], "emptying" => false} =
               conn |> get("/api/trash") |> json_response(200)
    end
  end
end
