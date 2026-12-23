defmodule EngramWeb.FoldersControllerBatchTest do
  use EngramWeb.ConnCase, async: true

  setup :authed_api_conn

  describe "POST /api/folders/batch-delete" do
    test "atomic cascading delete + idempotency replay", %{conn: conn, user: user, vault: vault} do
      {:ok, marker} = Engram.Notes.create_folder_marker(user, vault, "Projects")
      {:ok, child} = Engram.Notes.upsert_note(user, vault, %{path: "Projects/a.md"}, actor: "api")
      key = Ecto.UUID.generate()

      body =
        conn
        |> put_req_header("x-idempotency-key", key)
        |> post(~p"/api/folders/batch-delete", %{ids: [marker.id]})
        |> json_response(200)

      # `deleted` counts note rows: the child. The folder is a `folders` row,
      # not a marker note, so it is not counted (`Engram.Folders.batch_delete/4`).
      # deleted_attachments: 0 because no attachments were in the folder.
      assert body == %{"deleted" => 1, "deleted_attachments" => 0}
      assert {:ok, []} = Engram.Notes.list_explicit_folders(user, vault)
      # delete_folder/3 cascades — child note also gone.
      assert {:error, :not_found} = Engram.Notes.get_note_by_id(user, vault, child.id)

      # Replay
      replay =
        conn
        |> put_req_header("x-idempotency-key", key)
        |> post(~p"/api/folders/batch-delete", %{ids: [marker.id]})
        |> json_response(200)

      assert replay == body
    end

    test "empty ids list returns 200 with zero counts", %{conn: conn} do
      body =
        conn
        |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
        |> post(~p"/api/folders/batch-delete", %{ids: []})
        |> json_response(200)

      assert body == %{"deleted" => 0, "deleted_attachments" => 0}
    end

    test "missing idempotency key → 400", %{conn: conn, user: user, vault: vault} do
      {:ok, marker} = Engram.Notes.create_folder_marker(user, vault, "X")
      conn |> post(~p"/api/folders/batch-delete", %{ids: [marker.id]}) |> json_response(400)
    end

    test "404 on missing id rolls back all", %{conn: conn, user: user, vault: vault} do
      {:ok, marker} = Engram.Notes.create_folder_marker(user, vault, "X")
      {:ok, _child} = Engram.Notes.upsert_note(user, vault, %{path: "X/a.md"}, actor: "api")
      missing_id = Ecto.UUID.generate()

      body =
        conn
        |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
        |> post(~p"/api/folders/batch-delete", %{ids: [marker.id, missing_id]})
        |> json_response(404)

      assert body["error"] == "not_found"
      assert body["item_id"] == missing_id
    end
  end

  describe "POST /api/folders/batch-move" do
    test "atomic move + idempotency replay", %{conn: conn, user: user, vault: vault} do
      {:ok, src} = Engram.Notes.create_folder_marker(user, vault, "Projects")
      {:ok, dst} = Engram.Notes.create_folder_marker(user, vault, "Archive")
      {:ok, child} = Engram.Notes.upsert_note(user, vault, %{path: "Projects/a.md"}, actor: "api")

      body =
        conn
        |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
        |> post(~p"/api/folders/batch-move", %{ids: [src.id], target_parent_id: dst.id})
        |> json_response(200)

      # moved_attachments: 0 because no attachments were in the folder.
      assert body == %{"moved" => 1, "moved_attachments" => 0}
      {:ok, after_move} = Engram.Notes.get_note_by_id(user, vault, child.id)
      assert after_move.path == "Archive/Projects/a.md"
    end

    test "409 on cycle (move folder into its own descendant)", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      {:ok, parent} = Engram.Notes.create_folder_marker(user, vault, "a")
      {:ok, child} = Engram.Notes.create_folder_marker(user, vault, "a/b")

      body =
        conn
        |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
        |> post(~p"/api/folders/batch-move", %{ids: [parent.id], target_parent_id: child.id})
        |> json_response(409)

      # The batch_move_folders error contract returns {:error, {:cycle, id}}.
      assert body["error"] == "cycle"
      assert body["item_id"] == parent.id
    end

    test "409 when an attachment destination collides, no path in item_id", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      # Bug 5: the attachment-leg conflict now returns bare {:error, :conflict}
      # (Bug 1). The controller must render a clean 409 WITHOUT stuffing a file
      # PATH into item_id (clients expect item_id to be a folder UUID).
      {:ok, src} = Engram.Notes.create_folder_marker(user, vault, "Docs")
      {:ok, dst} = Engram.Notes.create_folder_marker(user, vault, "Archive")

      for p <- ["Docs/a.png", "Archive/Docs/a.png"] do
        {:ok, _} =
          Engram.Attachments.upsert_attachment(user, vault, %{
            "path" => p,
            "content_base64" => Base.encode64("x")
          })
      end

      body =
        conn
        |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
        |> post(~p"/api/folders/batch-move", %{ids: [src.id], target_parent_id: dst.id})
        |> json_response(409)

      assert body["error"] == "conflict"
      # item_id, if present, must NOT be a file path (must be nil or a UUID).
      refute body["item_id"] == "Archive/Docs/a.png"
      assert is_nil(body["item_id"]) or match?({:ok, _}, Ecto.UUID.cast(body["item_id"]))
    end

    test "moves a nested folder to the vault root via target_parent_id \"root\"", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      {:ok, _parent} = Engram.Notes.create_folder_marker(user, vault, "a")
      {:ok, child} = Engram.Notes.create_folder_marker(user, vault, "a/b")
      {:ok, note} = Engram.Notes.upsert_note(user, vault, %{path: "a/b/x.md"}, actor: "api")

      body =
        conn
        |> put_req_header("x-idempotency-key", Ecto.UUID.generate())
        |> post(~p"/api/folders/batch-move", %{ids: [child.id], target_parent_id: "root"})
        |> json_response(200)

      assert body == %{"moved" => 1, "moved_attachments" => 0}
      {:ok, moved} = Engram.Notes.get_note_by_id(user, vault, note.id)
      assert moved.path == "b/x.md"
    end
  end
end
