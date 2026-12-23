defmodule Engram.Attachments.NotePathTest do
  @moduledoc """
  No write puts an attachment at a note's path (`note_path_gate/1`): a
  device writes an attachment's bytes over the local file at its path, so
  one at `todo.md` replaces the user's note. Rows stored there before the
  rule still read, delete and move away, and take no write.

  The ChatGPT import is covered in `Engram.Attachments.RemoteImportTest`.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.Test.RandomText

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Direct
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Attachments.UploadLinks
  alias Engram.Attachments.Uploads
  alias Engram.Folders
  alias Engram.MCP.Handlers
  alias Engram.Notes
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory
  alias Engram.Workers.SealAttachment

  @note_paths ["todo.md", "a/Todo.MD", "todo.md.", "board.canvas", "a/Board.CANVAS"]
  @part 8 * 1024 * 1024

  setup do
    for flag <- ~w(direct_attachments attachments_v3 mcp_staged_uploads mcp_upload_links)a,
        do: ServiceConfig.put_override(flag, true)

    prev = Application.get_env(:engram, :storage_staging_bucket)
    Application.put_env(:engram, :storage_staging_bucket, "engram-test-upload-staging")
    on_exit(fn -> Application.put_env(:engram, :storage_staging_bucket, prev) end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    user = Engram.Billing.with_subscription(user)
    vault = Engram.Fixtures.insert_vault!(user, "Notes")
    %{user: user, vault: vault}
  end

  defp upsert(user, vault, path, content),
    do: Attachments.upsert_attachment(user, vault, %{path: path, content: content})

  defp legacy!(user, vault, path, content \\ "old"),
    do: Engram.Fixtures.note_path_attachment!(user, vault, path, content)

  defp live?(user, vault, path),
    do: match?({:ok, %Attachment{}}, Attachments.get_attachment_meta(user, vault, path))

  defp sealed_item(path, bytes) do
    id = Ecto.UUID.generate()
    key = SegmentedCipher.new_file_key()
    part = SegmentedCipher.seal_segment(bytes, key, id, 0, 1)

    {part,
     %{
       "client_upload_id" => id,
       "path" => path,
       "size_bytes" => byte_size(bytes),
       "file_key" => Base.encode64(key),
       "part_sha256" => [Base.encode64(:crypto.hash(:sha256, part))]
     }}
  end

  defp direct_complete(user, vault, id, bytes) do
    digest = Base.encode64(SegmentedCipher.plaintext_digest([bytes]))

    {:ok, [result]} =
      Direct.complete(user, vault, [%{"upload_id" => id, "plaintext_digest" => digest}])

    result
  end

  defp session(id), do: Repo.get(Upload, id, skip_tenant_check: true)

  describe "a new file at a note path is refused" do
    test "single request", %{user: user, vault: vault} do
      for path <- @note_paths do
        assert {:error, :note_path} = upsert(user, vault, path, "x"), path
        refute live?(user, vault, path)
      end
    end

    test "chunked start", %{user: user, vault: vault} do
      for path <- @note_paths do
        assert {:error, :note_path} =
                 Uploads.start(user, vault, %{path: path, size_bytes: 10, mtime: 1.0}),
               path
      end
    end

    test "direct start, as the web app sends it", %{user: user, vault: vault} do
      for path <- @note_paths do
        {_part, item} = sealed_item(path, "x")
        assert {:ok, [{:error, :note_path}]} = Direct.start(user, vault, [item]), path
      end
    end

    # The link page and the in-chat widget both start through this.
    test "direct start through an upload link", %{user: user, vault: vault} do
      {:ok, %{token: token}} = UploadLinks.mint(user, vault, "", [])
      {:ok, %{session_token: session}} = UploadLinks.redeem(token)
      {:ok, _user, link} = UploadLinks.resolve_session(session)

      for path <- @note_paths do
        {_part, item} = sealed_item(path, "x")

        assert {:ok, [{:error, :note_path}]} =
                 Direct.start(user, vault, [item], link: link),
               path
      end
    end

    test "staged start", %{user: user, vault: vault} do
      for path <- @note_paths do
        item = %{"path" => path, "size_bytes" => 2 * @part, "mtime" => 1.0}
        assert {:ok, [{:error, :note_path}]} = Direct.start(user, vault, [item], seal: :server)
      end
    end

    test "move", %{user: user, vault: vault} do
      {:ok, _} = upsert(user, vault, "a.txt", "x")

      for path <- @note_paths do
        assert {:error, :note_path} = Attachments.move_attachment(user, vault, "a.txt", path),
               path
      end

      assert live?(user, vault, "a.txt")
    end

    test "batch move to another folder", %{user: user, vault: vault} do
      legacy!(user, vault, "old.md")
      assert {:error, :note_path} = Attachments.batch_move(user, vault, ["old.md"], "b")
      assert live?(user, vault, "old.md")
    end

    test "the MCP move tool, naming the note tools", %{user: user, vault: vault} do
      {:ok, _} = upsert(user, vault, "a.txt", "x")

      assert {:error, {:note_path, text}} =
               Handlers.handle("move_attachment", user, vault, %{
                 "old_path" => "a.txt",
                 "new_path" => "a.md"
               })

      assert text =~ "create_note or write_note"
      assert live?(user, vault, "a.txt")
    end

    test "look-alike names stay allowed", %{user: user, vault: vault} do
      for path <- ["readme.txt", "a.md.png", "x.mdx", "notes.md/pic.png", "cmd", "t.base"] do
        assert {:ok, _} = upsert(user, vault, path, "x"), path
      end
    end
  end

  describe "a session opened before the rule is refused at its commit, and ends" do
    # "old" is what the live row holds: identical bytes get no exception.
    test "chunked, new bytes or the ones the row holds", %{user: user, vault: vault} do
      before = legacy!(user, vault, "todo.md", "old")

      for bytes <- ["new", "old"] do
        {:ok, up} = Uploads.start(user, vault, %{path: "t.txt", size_bytes: 3, mtime: 1.0})
        {:ok, _} = Uploads.put_part(user, vault, up.id, 1, bytes)
        :ok = Engram.Fixtures.repoint_upload!(user, up.id, "todo.md")

        assert {:error, :note_path} = Uploads.complete(user, vault, up.id), bytes
        refute session(up.id)
      end

      assert_unchanged(before)
    end

    test "direct, new bytes or the ones the row holds", %{user: user, vault: vault} do
      before = legacy!(user, vault, "todo.md", "old")

      for bytes <- ["new", "old"] do
        {part, item} = sealed_item("t.txt", bytes)
        {:ok, [{:ok, %{urls: [%{url: url}]}}]} = Direct.start(user, vault, [item])
        {:ok, _} = InMemory.put_presigned(url, part)
        id = item["client_upload_id"]
        :ok = Engram.Fixtures.repoint_upload!(user, id, "todo.md")

        assert {:error, :note_path} = direct_complete(user, vault, id, bytes), bytes
        refute session(id)
      end

      assert_unchanged(before)
    end

    test "staged: the seal job ends it, no retry", %{user: user, vault: vault} do
      bytes = random_text(@part + 3_000_000)
      <<p1::binary-size(@part), p2::binary>> = bytes
      sums = for p <- [p1, p2], do: Base.encode64(:crypto.hash(:sha256, p))

      item = %{
        "path" => "t.txt",
        "size_bytes" => byte_size(bytes),
        "mtime" => 1.0,
        "part_sha256" => sums
      }

      {:ok, [{:ok, %{upload_id: id, urls: urls}}]} =
        Direct.start(user, vault, [item], seal: :server)

      for %{n: n, url: url} <- urls,
          do: {:ok, _} = InMemory.put_presigned(url, Enum.at([p1, p2], n - 1))

      assert {:ok, {:sealing, _}} = Direct.complete_staged(user, vault, id)
      :ok = Engram.Fixtures.repoint_upload!(user, id, "todo.md")

      [job] = all_enqueued(worker: SealAttachment, args: %{"upload_id" => id})
      assert :ok = perform_job(SealAttachment, job.args)
      assert %{seal_error: "note_path", completed_at: nil} = session(id)
      refute live?(user, vault, "todo.md")
    end
  end

  describe "a row already at a note path" do
    setup %{user: user, vault: vault} do
      %{att: legacy!(user, vault, "a/todo.md")}
    end

    test "reads and deletes", %{user: user, vault: vault} do
      assert {:ok, %Attachment{path: "a/todo.md"}} =
               Attachments.get_attachment(user, vault, "a/todo.md")

      assert :ok = Attachments.delete_attachment(user, vault, "a/todo.md")
      refute live?(user, vault, "a/todo.md")
    end

    test "moves away, and onto itself", %{user: user, vault: vault, att: %{id: id}} do
      assert {:ok, %{id: ^id}} =
               Attachments.move_attachment(user, vault, "a/todo.md", "a/todo.md")

      assert {:ok, %{id: ^id}} =
               Attachments.move_attachment(user, vault, "a/todo.md", "a/todo.txt")
    end

    test "does not block its folder's rename", %{user: user, vault: vault} do
      assert {:ok, 1} = Attachments.rename_folder(user, vault, "a", "b")
      assert live?(user, vault, "b/todo.md")
    end

    test "accepts no write: not new bytes, not its own, not for a lost blob",
         %{user: user, vault: vault, att: att} do
      assert {:error, :note_path} = upsert(user, vault, "a/todo.md", "new")
      assert {:error, :note_path} = upsert(user, vault, "a/todo.md", "old")
      _ = InMemory.delete(att.storage_key)
      assert {:error, :note_path} = upsert(user, vault, "a/todo.md", "old")

      {_part, item} = sealed_item("a/todo.md", "new")
      assert {:ok, [{:error, :note_path}]} = Direct.start(user, vault, [item])

      assert {:error, :note_path} =
               Uploads.start(user, vault, %{path: "a/todo.md", size_bytes: 3, mtime: 1.0})

      assert_unchanged(att)
    end

    test "stays in the trash when its folder's delete is undone; the rest comes back",
         %{user: user, vault: vault, att: att} do
      {:ok, _} = upsert(user, vault, "a/pic.png", "png")

      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "a/todo.md", content: "x"}, actor: "api")

      op_id = Ecto.UUID.generate()

      assert {:ok, %{notes: 1, attachments: 2}} =
               Folders.delete(user, vault, "a", recursive: true, op_id: op_id)

      assert {:ok, restored} = Folders.restore_op(user, vault, op_id)
      assert %{notes: 1, attachments: 1, skipped: [skipped]} = restored
      assert %{path: "a/todo.md", kind: "attachment", reason: :note_path} = skipped

      assert live?(user, vault, "a/pic.png")
      refute live?(user, vault, "a/todo.md")
      assert %{deleted_at: %DateTime{}} = Repo.get!(Attachment, att.id, skip_tenant_check: true)
      assert {:ok, %{id: id}} = Notes.get_note(user, vault, "a/todo.md")
      assert id == note.id
    end
  end

  defp assert_unchanged(%{id: id} = before) do
    now = Repo.get!(Attachment, id, skip_tenant_check: true)
    assert {now.storage_key, now.seq} == {before.storage_key, before.seq}
  end
end
