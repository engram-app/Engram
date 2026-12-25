defmodule Engram.MCP.HandlersTest do
  use Engram.DataCase, async: false

  alias Engram.Attachments
  alias Engram.MCP.Handlers
  alias Engram.MCP.Tools
  alias Engram.Notes

  setup do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
    Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts -> :ok end)
    Mox.stub(Engram.MockStorage, :delete, fn _key -> :ok end)

    user = insert(:user)
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  describe "rmw_upsert/4: locked read-modify-write" do
    # MCP write tools are read-modify-write: read -> rebuild -> upsert. A write
    # landing between the read and the upsert used to be silently deleted by
    # the full-content merge (2026-07-07: MCP appends erased). The write now
    # re-reads the row locked; if it moved, the rebuild runs again on the
    # locked row, so the concurrent write is kept and built upon.
    test "a write landing inside the rebuild is kept and rebuilt upon", ctx do
      %{user: user, vault: vault} = ctx
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "r.md", "content" => "base", "mtime" => 1.0},
          actor: "api"
        )

      assert {:ok, _} =
               Handlers.rmw_upsert(user, vault, "r.md", fn content ->
                 {:ok, _} =
                   Notes.upsert_note(
                     user,
                     vault,
                     %{"path" => "r.md", "content" => "base\nconcurrent", "mtime" => 2.0},
                     actor: "api"
                   )

                 content <> "\nappended"
               end)

      {:ok, note} = Notes.get_note(user, vault, "r.md")
      assert {:ok, "base\nconcurrent\nappended"} = Notes.authoritative_content(user, note)
    end

    # append_to_note's position: start guard runs INSIDE the rebuild function
    # so it checks the locked content rmw_upsert actually rebuilds from, not a
    # snapshot read before the lock (a concurrent write could land in between
    # and slip an unsafe shape through).
    test "rebuild may refuse with {:error, msg} and nothing is written", ctx do
      %{user: user, vault: vault} = ctx
      alias Engram.Notes
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "refuse.md",
            "content" => "base",
            "mtime" => 1.0
          },
          actor: "api"
        )

      assert {:error, "nope"} =
               Handlers.rmw_upsert(user, vault, "refuse.md", fn _content -> {:error, "nope"} end)

      {:ok, note} = Notes.get_note(user, vault, "refuse.md")
      assert {:ok, "base"} = Notes.authoritative_content(user, note)
    end
  end

  describe "rename_folder handler" do
    test "cascades attachments and reports both counts", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Docs/a.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:ok, msg, _} =
               Handlers.handle("rename_folder", user, vault, %{
                 "old_folder" => "Docs",
                 "new_folder" => "Archive"
               })

      assert msg =~ "1 attachment"

      {:ok, metas} = Attachments.list_attachments(user, vault)
      assert Enum.map(metas, & &1.path) == ["Archive/a.png"]
    end
  end

  describe "rename_folder handler: target sanitizing" do
    for {input, expected} <- [
          {"../evil", "evil"},
          {"/abs", "abs"},
          {"a/../../b", "a/b"},
          {"nul\0byte", "nulbyte"},
          {"%2e%2e/enc", "enc"}
        ] do
      test "#{inspect(input)} -> #{expected}", %{user: user, vault: vault} do
        {:ok, _} =
          Attachments.upsert_attachment(user, vault, %{
            "path" => "Docs/a.png",
            "content_base64" => Base.encode64("x")
          })

        {:ok, n} = Notes.upsert_note(user, vault, %{path: "Docs/n.md"}, actor: "api")

        assert {:ok, _msg, _} =
                 Handlers.handle("rename_folder", user, vault, %{
                   "old_folder" => "Docs",
                   "new_folder" => unquote(input)
                 })

        user = Engram.Repo.reload!(user)
        {:ok, note} = Notes.get_note_by_id(user, vault, n.id)
        assert note.path == unquote(expected) <> "/n.md"
        {:ok, metas} = Attachments.list_attachments(user, vault)
        assert Enum.map(metas, & &1.path) == [unquote(expected) <> "/a.png"]
      end
    end

    test "a target that cleans to empty is refused", %{user: user, vault: vault} do
      {:ok, n} = Notes.upsert_note(user, vault, %{path: "Docs/n.md"}, actor: "api")

      assert {:error, _} =
               Handlers.handle("rename_folder", user, vault, %{
                 "old_folder" => "Docs",
                 "new_folder" => ".."
               })

      {:ok, note} = Notes.get_note_by_id(Engram.Repo.reload!(user), vault, n.id)
      assert note.path == "Docs/n.md"
    end
  end

  describe "move_attachment handler" do
    test "moves a single attachment", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "a.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:ok, msg, _} =
               Handlers.handle("move_attachment", user, vault, %{
                 "old_path" => "a.png",
                 "new_path" => "img/a.png"
               })

      assert msg =~ "img/a.png"

      {:ok, metas} = Attachments.list_attachments(user, vault)
      assert Enum.map(metas, & &1.path) == ["img/a.png"]
    end

    test "move_attachment registered as a tool" do
      assert {:ok, %{name: "move_attachment"}} = Tools.get("move_attachment")
    end

    test "an unexpected crypto error returns a clean message, not a crash", %{
      user: user,
      vault: vault
    } do
      # Bug 2: move_attachment's crypto `with` head can return {:error, reason}
      # (e.g. an unrecognised DEK blob) that the handler used to leave unmatched
      # → CaseClauseError → 500. A corrupt encrypted_dek triggers
      # {:error, :unrecognised_blob} out of Crypto.get_dek/1.
      corrupt = user |> Ecto.Changeset.change(encrypted_dek: :crypto.strong_rand_bytes(32))
      {:ok, corrupt_user} = Engram.Repo.update(corrupt, skip_tenant_check: true)

      assert {:error, msg} =
               Handlers.handle("move_attachment", corrupt_user, vault, %{
                 "old_path" => "a.png",
                 "new_path" => "img/a.png"
               })

      assert msg =~ "Could not move attachment"

      # Still the point of this test: a reason from the crypto path can carry
      # decrypted struct fields, so it is logged, never rendered. It used to be
      # inspect/1'd straight into the body.
      refute msg =~ "unrecognised_blob"
    end
  end

  describe "delete_attachment handler" do
    test "deletes the attachment and broadcasts the delete to plugins", %{
      user: user,
      vault: vault
    } do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/a.png",
          "content_base64" => Base.encode64("x")
        })

      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      assert {:ok, msg, %{"path" => "img/a.png", "deleted" => true}} =
               Handlers.handle("delete_attachment", user, vault, %{"path" => "img/a.png"})

      assert msg =~ "Attachment deleted: img/a.png"
      assert {:ok, []} = Attachments.list_attachments(user, vault)

      assert_receive %Phoenix.Socket.Broadcast{
        event: "note_changed",
        payload: %{"event_type" => "delete", "kind" => "attachment", "path" => "img/a.png"}
      }
    end

    test "an absent path says so instead of reporting a delete", %{user: user, vault: vault} do
      assert {:ok, msg, %{"path" => "nope.png", "deleted" => false}} =
               Handlers.handle("delete_attachment", user, vault, %{"path" => "nope.png"})

      assert msg =~ "No attachment at: nope.png"
    end

    # #2159: the blob outlives the soft delete; AttachmentBlobGC reaps it.
    test "keeps the stored blob for the GC", %{user: user, vault: vault} do
      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "b.png",
          "content_base64" => Base.encode64("x")
        })

      test_pid = self()

      Mox.stub(Engram.MockStorage, :delete, fn key ->
        send(test_pid, {:blob_deleted, key})
        :ok
      end)

      assert {:ok, _, %{"deleted" => true}} =
               Handlers.handle("delete_attachment", user, vault, %{"path" => "b.png"})

      storage_key = att.storage_key
      refute_received {:blob_deleted, ^storage_key}
    end

    test "reports the sanitized path that was deleted", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/c.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:ok, msg, %{"path" => "img/c.png", "deleted" => true}} =
               Handlers.handle("delete_attachment", user, vault, %{"path" => "/img/c.png"})

      assert msg =~ "Attachment deleted: img/c.png"
    end

    test "an empty path, or one that sanitizes to empty, is refused", %{user: user, vault: vault} do
      for args <- [%{}, %{"path" => ""}, %{"path" => "/"}, %{"path" => ".."}] do
        assert {:error, "path is required"} =
                 Handlers.handle("delete_attachment", user, vault, args)
      end
    end

    test "a crypto failure is an error, not a reported no-op", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "d.png",
          "content_base64" => Base.encode64("x")
        })

      Engram.Crypto.DekCache.invalidate(user.id)
      corrupt = user |> Ecto.Changeset.change(encrypted_dek: :crypto.strong_rand_bytes(32))
      {:ok, corrupt_user} = Engram.Repo.update(corrupt, skip_tenant_check: true)

      assert {:error, msg} =
               Handlers.handle("delete_attachment", corrupt_user, vault, %{"path" => "d.png"})

      assert msg =~ "Could not delete attachment"
      refute msg =~ "unrecognised_blob"
    end
  end

  describe "rename_folder handler error path" do
    # Bug 2: Folders.rename's spec is {:ok, counts()} | {:error, term()} — it can
    # surface a non-:conflict {:error, reason} (the attachment leg's move can
    # return an arbitrary crypto error). The handler used to match only
    # {:ok,_}/:conflict, so any other error → CaseClauseError → 500. The
    # catch-all clause must exist and produce a clean user-facing message.
    test "the handler has a catch-all clause returning a clean message" do
      src = File.read!("lib/engram/mcp/handlers.ex")

      [_, rename_body | _] = String.split(src, ~r/def handle\("rename_folder"/)

      handler = rename_body |> String.split(~r/\n  def handle\(/) |> hd()

      assert handler =~ ~r/\{:error,\s*reason\}/,
             "rename_folder handler must catch a generic {:error, reason} " <>
               "(Bug 2) so a non-:conflict coordinator error doesn't 500"

      assert handler =~ "Could not rename folder"
    end
  end

  describe "read_notes handler" do
    test "batch-reads multiple notes in one call", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "A.md", "content" => "alpha", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "B.md", "content" => "beta", "mtime" => 1.0},
          actor: "api"
        )

      assert {:ok, body, _} =
               Handlers.handle("read_notes", user, vault, %{"paths" => ["A.md", "B.md"]})

      assert body =~ "alpha"
      assert body =~ "beta"
    end

    test "reports a missing path inline without failing the batch", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "A.md", "content" => "alpha", "mtime" => 1.0},
          actor: "api"
        )

      assert {:ok, body, _} =
               Handlers.handle("read_notes", user, vault, %{"paths" => ["A.md", "gone.md"]})

      assert body =~ "alpha"
      assert body =~ "Note not found: gone.md"
    end

    # A client that lists a folder and reads all of it sent more than 20 paths
    # and was refused every time (prod 2026-12-24).
    for outline <- [false, true] do
      test "reads more than 20 paths 20 at a time, outline #{outline}", ctx do
        %{user: user, vault: vault} = ctx
        {:ok, user} = Engram.Crypto.ensure_user_dek(user)

        for i <- [1, 20, 21, 40, 41] do
          {:ok, _} =
            Notes.upsert_note(
              user,
              vault,
              %{"path" => "n#{i}.md", "content" => "# H#{i}", "mtime" => 1.0},
              actor: "api"
            )
        end

        paths = for i <- 1..41, do: "n#{i}.md"
        args = %{"paths" => paths, "outline" => unquote(outline)}

        read = fn cursor ->
          args = if cursor, do: Map.put(args, "cursor", cursor), else: args
          assert {:ok, body, reply} = Handlers.handle("read_notes", user, vault, args)
          assert body =~ "More remains." == (reply["next_cursor"] != nil)
          {Enum.map(reply["notes"], & &1["path"]), reply["next_cursor"]}
        end

        {first, cursor} = read.(nil)
        {second, cursor} = read.(cursor)
        {third, last} = read.(cursor)

        assert Enum.map([first, second, third], &length/1) == [20, 20, 1]
        assert first ++ second ++ third == paths
        assert last == nil
      end
    end

    test "exactly 20 paths leave no cursor", %{user: user, vault: vault} do
      paths = for i <- 1..20, do: "n#{i}.md"

      assert {:ok, _body, %{"next_cursor" => nil}} =
               Handlers.handle("read_notes", user, vault, %{"paths" => paths})
    end

    test "a page that ends early on a long list skips no path", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      long = Enum.map_join(1..100, "\n\n", &"## H#{&1}\n\n#{String.duplicate("word ", 200)}")

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "n20.md", "content" => long, "mtime" => 1.0},
          actor: "api"
        )

      paths = for i <- 1..41, do: "n#{i}.md"

      pages =
        Stream.unfold(%{"paths" => paths}, fn
          nil ->
            nil

          args ->
            {:ok, _, reply} = Handlers.handle("read_notes", user, vault, args)
            cursor = reply["next_cursor"]
            {Enum.map(reply["notes"], & &1["path"]), cursor && Map.put(args, "cursor", cursor)}
        end)

      # A cut note repeats its path once per part.
      assert pages |> Stream.take(50) |> Enum.concat() |> Enum.dedup() == paths
    end

    # Element typing (`paths` is declared `array of string`) is enforced by the
    # dispatch-level schema validator before the handler runs — pinned in
    # `EngramWeb.McpControllerTest`, "read_notes with wrong-typed elements inside
    # a correctly-shaped array returns -32_602". The handler keeps only the two
    # checks the schema does not declare: minItems and maxItems.

    test "registered as a tool",
      do: assert({:ok, %{name: "read_notes"}} = Tools.get("read_notes"))
  end

  describe "create_folder handler: path sanitizing" do
    for {input, expected} <- [
          {"../x", "x"},
          {"/abs", "abs"},
          {"a/../../b", "a/b"},
          {"nul\0byte", "nulbyte"},
          {"%2e%2e/enc", "enc"}
        ] do
      test "stores #{inspect(input)} as #{expected}", %{user: user, vault: vault} do
        assert {:ok, _msg, %{"folder" => unquote(expected)}} =
                 Handlers.handle("create_folder", user, vault, %{"folder" => unquote(input)})

        {:ok, names} = Notes.list_explicit_folders(Engram.Repo.reload!(user), vault)
        assert names == [unquote(expected)]
      end
    end

    test "a tool's folder is refused with the reason", %{user: user, vault: vault} do
      assert {:error, msg} =
               Handlers.handle("create_folder", user, vault, %{"folder" => "a/node_modules"})

      assert msg =~ "developer tools"
    end

    test "a folder that sanitizes to the root is refused", %{user: user, vault: vault} do
      assert {:error, _} = Handlers.handle("create_folder", user, vault, %{"folder" => ".."})
    end
  end

  describe "delete_folder handler" do
    test "deletes an empty folder", %{user: user, vault: vault} do
      {:ok, _} = Notes.create_folder_marker(user, vault, "Empty")

      assert {:ok, msg, _} = Handlers.handle("delete_folder", user, vault, %{"folder" => "Empty"})
      assert msg =~ "Folder deleted: Empty"
    end

    test "refuses a non-empty folder and reports counts", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      # A refusal to act, not a completed delete (#1660). Reporting it as
      # success told the caller the folder was gone, so it never re-issued
      # with recursive: true.
      assert {:error, msg} = Handlers.handle("delete_folder", user, vault, %{"folder" => "Docs"})
      assert msg =~ "recursive: true"
      assert msg =~ "1 notes"
    end

    test "recursive deletes contents", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      assert {:ok, msg, _} =
               Handlers.handle("delete_folder", user, vault, %{
                 "folder" => "Docs",
                 "recursive" => true
               })

      assert msg =~ "Folder deleted: Docs"
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/a.md")
    end

    test "refuses to delete the vault root", %{user: user, vault: vault} do
      assert {:error, msg} = Handlers.handle("delete_folder", user, vault, %{"folder" => ""})
      assert msg =~ "root"
    end

    test "registered as a tool",
      do: assert({:ok, %{name: "delete_folder"}} = Tools.get("delete_folder"))
  end

  describe "list_folder attachment visibility" do
    test "lists attachments alongside notes", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Docs/p.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:ok, body, _structured} =
               Handlers.handle("list_folder", user, vault, %{"folder" => "Docs"})

      assert body =~ "Docs/a.md"
      assert body =~ "Docs/p.png"
      assert body =~ "(attachment)"
    end

    test "attachment listing is non-recursive", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Docs/Sub/deep.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:ok, body, _structured} =
               Handlers.handle("list_folder", user, vault, %{"folder" => "Docs"})

      refute body =~ "deep.png"
    end

    test "renders an attachments-only folder (no notes)", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Docs/p.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:ok, body, _structured} =
               Handlers.handle("list_folder", user, vault, %{"folder" => "Docs"})

      assert body =~ "Docs/p.png"
      assert body =~ "(attachment)"
      refute body =~ "No notes found"
    end
  end

  describe "list_folder paging" do
    test "pages notes by cursor; attachments and subfolders only on page one", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      for i <- 1..3 do
        {:ok, _} =
          Notes.upsert_note(
            user,
            vault,
            %{"path" => "Pg/n#{i}.md", "content" => "x", "mtime" => 1.0},
            actor: "api"
          )
      end

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Pg/p.png",
          "content_base64" => Base.encode64("x")
        })

      args = %{"folder" => "Pg", "limit" => 2}
      {:ok, text1, page1} = Handlers.handle("list_folder", user, vault, args)
      assert length(page1["notes"]) == 2
      assert is_binary(page1["next_cursor"])
      assert page1["truncated"] == true
      assert length(page1["attachments"]) == 1
      assert text1 =~ page1["next_cursor"]

      {:ok, _, page2} =
        Handlers.handle("list_folder", user, vault, Map.put(args, "cursor", page1["next_cursor"]))

      assert length(page2["notes"]) == 1
      assert page2["next_cursor"] == nil
      assert page2["truncated"] == false
      assert page2["attachments"] == []

      paths = Enum.map(page1["notes"] ++ page2["notes"], & &1["path"])
      assert Enum.sort(paths) == ["Pg/n1.md", "Pg/n2.md", "Pg/n3.md"]
    end

    # Claude Code moves a reply over 50,000 characters to a file.
    test "a big folder comes in replies under 50,000 characters, each entry once", ctx do
      {:ok, user} = Engram.Crypto.ensure_user_dek(ctx.user)
      vault = ctx.vault
      pad = String.duplicate("long name ", 18)

      folders = for i <- 1..150, do: "Big/#{pad}#{i}"

      for chunk <- Enum.chunk_every(folders, 50),
          do: Engram.Folders.create_markers(user, vault, chunk)

      notes = for i <- 1..120, do: "Big/#{pad}note #{i}.md"
      for path <- notes, do: Engram.Fixtures.insert_note!(user, vault, %{path: path, title: path})

      replies =
        Stream.unfold(%{"folder" => "Big"}, fn
          nil ->
            nil

          args ->
            {:ok, text, reply} = Handlers.handle("list_folder", user, vault, args)
            next = reply["next_cursor"]
            {{text, reply}, next && Map.put(args, "cursor", next)}
        end)
        |> Enum.take(20)

      for {text, reply} <- replies do
        assert String.length(text) + String.length(Jason.encode!(reply)) < 50_000
        assert reply["truncated"] == is_binary(reply["next_cursor"])
      end

      assert length(replies) in 3..19

      listed = fn key, field ->
        Enum.flat_map(replies, fn {_, r} -> Enum.map(r[key], & &1[field]) end)
      end

      assert Enum.sort(listed.("folders", "folder")) == Enum.sort(folders)
      assert Enum.sort(listed.("notes", "path")) == Enum.sort(notes)
    end

    test "no cursor on a small folder: everything, next_cursor null", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "S/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      assert {:ok, _, %{"notes" => [_], "next_cursor" => nil, "truncated" => false}} =
               Handlers.handle("list_folder", user, vault, %{"folder" => "S"})
    end

    test "a forged cursor is an error, not an empty folder", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "S/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      assert {:error, {:invalid_cursor, "Invalid cursor" <> _}} =
               Handlers.handle("list_folder", user, vault, %{"folder" => "S", "cursor" => "x"})
    end
  end

  describe "list_folder subfolders (absorbs list_folders, #1660 3.5)" do
    test "reports direct subfolders; recursive reports every descendant with counts", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      for p <- ["A/a.md", "A/B/b.md", "A/B/C/c.md", "Z/z.md"],
          do:
            {:ok, _} =
              Notes.upsert_note(user, vault, %{"path" => p, "content" => "x", "mtime" => 1.0},
                actor: "api"
              )

      {:ok, _, direct} = Handlers.handle("list_folder", user, vault, %{"folder" => "A"})
      assert Enum.map(direct["folders"], & &1["folder"]) == ["A/B"]

      {:ok, _, all} =
        Handlers.handle("list_folder", user, vault, %{"folder" => "", "recursive" => true})

      assert Enum.map(all["folders"], & &1["folder"]) |> Enum.sort() == ["A", "A/B", "A/B/C", "Z"]
      assert Enum.find(all["folders"], &(&1["folder"] == "A/B"))["count"] == 1
    end

    test "non-recursive root lists only top-level folders", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      for p <- ["A/a.md", "A/B/b.md", "Z/z.md"],
          do:
            {:ok, _} =
              Notes.upsert_note(user, vault, %{"path" => p, "content" => "x", "mtime" => 1.0},
                actor: "api"
              )

      {:ok, _, root} = Handlers.handle("list_folder", user, vault, %{"folder" => ""})
      assert Enum.map(root["folders"], & &1["folder"]) |> Enum.sort() == ["A", "Z"]
    end

    test "a folder with no subfolders returns an empty folders list", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Leaf/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, _, structured} = Handlers.handle("list_folder", user, vault, %{"folder" => "Leaf"})
      assert structured["folders"] == []
    end

    test "renders subfolders in the text even when the folder has no direct notes or attachments",
         %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      for p <- ["A/a.md", "Z/z.md"],
          do:
            {:ok, _} =
              Notes.upsert_note(user, vault, %{"path" => p, "content" => "x", "mtime" => 1.0},
                actor: "api"
              )

      {:ok, body, structured} = Handlers.handle("list_folder", user, vault, %{"folder" => ""})

      assert structured["notes"] == []
      assert structured["attachments"] == []
      assert Enum.map(structured["folders"], & &1["folder"]) |> Enum.sort() == ["A", "Z"]

      assert body =~ "**Folder:** (root)"
      assert body =~ "**Subfolders:**"
      assert body =~ "| A | 1 |"
      assert body =~ "| Z | 1 |"
      refute body =~ "No notes found"
    end

    # `list_folders_with_counts/2` only returns a row for a folder that holds
    # a note DIRECTLY — an intermediate folder like "P" here has no row of
    # its own (only "P/Q" does), so deriving subfolders purely from existing
    # rows made "P" invisible at the root and its only note unreachable by
    # navigation.
    test "an intermediate folder with no direct notes is still a navigable child", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "P/Q/x.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, _, root} = Handlers.handle("list_folder", user, vault, %{"folder" => ""})
      assert root["folders"] == [%{"folder" => "P", "count" => 0}]

      {:ok, _, p} = Handlers.handle("list_folder", user, vault, %{"folder" => "P"})
      assert p["folders"] == [%{"folder" => "P/Q", "count" => 1}]

      {:ok, _, all} =
        Handlers.handle("list_folder", user, vault, %{"folder" => "", "recursive" => true})

      assert all["folders"] == [
               %{"folder" => "P", "count" => 0},
               %{"folder" => "P/Q", "count" => 1}
             ]
    end

    test "prefix safety: a folder name is not a prefix match for a same-named sibling", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      for p <- ["A/a.md", "AB/b.md"],
          do:
            {:ok, _} =
              Notes.upsert_note(user, vault, %{"path" => p, "content" => "x", "mtime" => 1.0},
                actor: "api"
              )

      {:ok, _, direct} = Handlers.handle("list_folder", user, vault, %{"folder" => "A"})
      assert direct["folders"] == []
    end
  end

  # #3244: a folder that holds only attachments was in no listing.
  describe "folders that hold attachments" do
    setup %{user: user} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      %{user: user}
    end

    defp put_file!(user, vault, path) do
      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => path,
          "content_base64" => Base.encode64("bytes of " <> path)
        })

      att
    end

    defp put_text!(user, vault, path) do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => path, "content" => "x", "mtime" => 1.0},
          actor: "api"
        )
    end

    # `{folder, count}` rows of `list_folder`.
    defp children(user, vault, folder, args \\ %{}) do
      {:ok, _, %{"folders" => rows}} =
        Handlers.handle("list_folder", user, vault, Map.put(args, "folder", folder))

      Enum.map(rows, &{&1["folder"], &1["count"]})
    end

    defp tree(user, vault), do: children(user, vault, "", %{"recursive" => true})

    # The retired `list_folders`, minus the root row `list_folder` never shows.
    defp listed(user, vault) do
      {:ok, _, %{"folders" => rows}} = Handlers.handle("list_folders", user, vault, %{})
      for %{"folder" => f, "count" => c} <- rows, f != "", do: {f, c}
    end

    test "is listed at the root, nested and recursive, count 0", %{user: u, vault: v} do
      put_file!(u, v, "Top/a.png")
      put_file!(u, v, "P/Q/R/b.png")

      assert children(u, v, "") == [{"P", 0}, {"Top", 0}]
      assert children(u, v, "P") == [{"P/Q", 0}]
      assert children(u, v, "P/Q") == [{"P/Q/R", 0}]
      assert tree(u, v) == [{"P", 0}, {"P/Q", 0}, {"P/Q/R", 0}, {"Top", 0}]
      assert listed(u, v) == tree(u, v)
    end

    test "a mixed folder keeps its note count", %{user: u, vault: v} do
      put_text!(u, v, "Mix/a.md")
      put_text!(u, v, "Mix/b.md")
      put_file!(u, v, "Mix/c.png")
      put_file!(u, v, "Mix/Files/d.png")
      put_text!(u, v, "Deep/Down/n.md")
      put_text!(u, v, "root.md")

      assert tree(u, v) == [{"Deep", 0}, {"Deep/Down", 1}, {"Mix", 2}, {"Mix/Files", 0}]
      assert listed(u, v) == tree(u, v)
    end

    test "an attachment at the root adds no folder", %{user: u, vault: v} do
      put_file!(u, v, "loose.png")
      assert tree(u, v) == []
      assert listed(u, v) == []
    end

    # Each step lists first, so a cache entry that outlived the write would show.
    test "a create, move, delete and restore each show at once", %{user: u, vault: v} do
      put_file!(u, v, "One/a.png")
      assert tree(u, v) == [{"One", 0}]

      put_file!(u, v, "Two/b.png")
      assert tree(u, v) == [{"One", 0}, {"Two", 0}]

      {:ok, _, _} =
        Handlers.handle("move_attachment", u, v, %{
          "old_path" => "Two/b.png",
          "new_path" => "Three/Sub/b.png"
        })

      assert tree(u, v) == [{"One", 0}, {"Three", 0}, {"Three/Sub", 0}]

      op = Ecto.UUID.generate()
      :deleted = Attachments.delete_attachment_reporting(u, v, "Three/Sub/b.png", op_id: op)
      assert tree(u, v) == [{"One", 0}]

      {:ok, _, %{"attachments" => 1}} =
        Handlers.handle("restore_deleted", u, v, %{"op_id" => op})

      assert tree(u, v) == [{"One", 0}, {"Three", 0}, {"Three/Sub", 0}]
      assert listed(u, v) == tree(u, v)
    end

    test "a renamed folder is listed at its new path", %{user: u, vault: v} do
      put_file!(u, v, "Old/Sub/a.png")
      assert tree(u, v) == [{"Old", 0}, {"Old/Sub", 0}]

      {:ok, _, _} =
        Handlers.handle("rename_folder", u, v, %{"old_folder" => "Old", "new_folder" => "New"})

      assert tree(u, v) == [{"New", 0}, {"New/Sub", 0}]
    end

    test "a deleted folder is gone, with every folder under it", %{user: u, vault: v} do
      put_file!(u, v, "Gone/Sub/a.png")
      put_file!(u, v, "Kept/b.png")
      assert tree(u, v) == [{"Gone", 0}, {"Gone/Sub", 0}, {"Kept", 0}]

      {:ok, _, _} =
        Handlers.handle("delete_folder", u, v, %{"folder" => "Gone", "recursive" => true})

      assert tree(u, v) == [{"Kept", 0}]
    end

    # A row whose reference is not trusted yet (an older writer) is placed by path.
    test "a row with a stale folder reference is still placed", %{user: u, vault: v} do
      att = put_file!(u, v, "Stale/Sub/a.png")

      Repo.query!(
        "UPDATE attachments SET folder_ref_id = NULL, folder_ref_stamp = NULL WHERE id = $1",
        [Ecto.UUID.dump!(att.id)]
      )

      assert tree(u, v) == [{"Stale", 0}, {"Stale/Sub", 0}]
    end

    test "page two does not repeat the folders", %{user: u, vault: v} do
      for i <- 1..3, do: put_text!(u, v, "Pg/n#{i}.md")
      put_file!(u, v, "Pg/Files/a.png")

      args = %{"folder" => "Pg", "limit" => 2}
      {:ok, _, page1} = Handlers.handle("list_folder", u, v, args)
      assert page1["folders"] == [%{"folder" => "Pg/Files", "count" => 0}]

      {:ok, _, page2} =
        Handlers.handle("list_folder", u, v, Map.put(args, "cursor", page1["next_cursor"]))

      assert length(page2["notes"]) == 1
      assert page2["folders"] == []
    end

    test "another vault's or user's attachments never list a folder", %{user: u, vault: v} do
      sibling = insert(:vault, user: u)
      {:ok, stranger} = Engram.Crypto.ensure_user_dek(insert(:user))
      theirs = insert(:vault, user: stranger)

      put_file!(u, v, "Mine/a.png")
      put_file!(u, sibling, "Sibling/b.png")
      put_file!(stranger, theirs, "Theirs/c.png")

      assert tree(u, v) == [{"Mine", 0}]
      assert tree(u, sibling) == [{"Sibling", 0}]
      assert tree(stranger, theirs) == [{"Theirs", 0}]

      # RLS hides a vault the caller does not own, so its cached list is never
      # reached either: the seq read finds no vault row.
      assert_raise MatchError, fn -> Attachments.list_folders(u, theirs) end
    end

    test "a second call at the same seq reads no attachment row for folders", ctx do
      %{user: u, vault: v} = ctx
      put_file!(u, v, "Once/a.png")
      assert {:ok, ["Once"]} = Attachments.list_folders(u, v)

      {result, queries} =
        Engram.QueryRecorder.record(fn -> Attachments.list_folders(u, v) end)

      assert result == {:ok, ["Once"]}
      assert Engram.QueryPlan.reading(queries, "attachments") == []
    end
  end
end
