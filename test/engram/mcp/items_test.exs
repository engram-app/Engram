defmodule Engram.MCP.ItemsTest do
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.{Attachments, Notes, Repo}
  alias Engram.MCP.{Handlers, Items, Tools}
  alias Engram.Vaults.SeqGate

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put_note(%{user: user, vault: vault}, path) do
    {:ok, _} = Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")
  end

  defp put_att(%{user: user, vault: vault}, path) do
    {:ok, _} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("x")
      })
  end

  defp note?(ctx, path), do: Notes.note_exists?(ctx.user, ctx.vault, path)

  defp att?(ctx, path),
    do: match?({:ok, %{}}, Attachments.get_attachment_meta(ctx.user, ctx.vault, path))

  defp move(ctx, paths, to),
    do: Items.move(ctx.user, ctx.vault, %{"paths" => paths, "to" => to})

  defp delete(ctx, paths, extra \\ %{}),
    do: Items.delete(ctx.user, ctx.vault, Map.put(extra, "paths", paths))

  # Another writer queues on the vault's gate while the first write holds it,
  # then keeps it, so the next write waits and is shed.
  defp hold_gate_after_first_write(vault_id) do
    wait = Application.fetch_env!(:engram, :seq_gate_wait_ms)
    test = self()
    id = "hold-gate-#{vault_id}"

    :telemetry.attach(
      id,
      [:engram, :seq_gate, :hold],
      fn _, _, _, _ ->
        if self() == test do
          :telemetry.detach(id)
          pid = spawn(fn -> SeqGate.with_vault(vault_id, fn -> Process.sleep(:infinity) end) end)
          on_exit(fn -> Process.exit(pid, :kill) end)
          wait_until(fn -> SeqGate.contended?(vault_id) end)
          Application.put_env(:engram, :seq_gate_wait_ms, 50)
        end
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(id)
      Application.put_env(:engram, :seq_gate_wait_ms, wait)
    end)
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the second writer never queued")
      true -> Process.sleep(5) && wait_until(fun, tries - 1)
    end
  end

  # Another writer holds the vault's gate for the whole test.
  defp hold_gate(vault_id) do
    wait = Application.fetch_env!(:engram, :seq_gate_wait_ms)
    test = self()

    pid =
      spawn(fn ->
        SeqGate.with_vault(vault_id, fn ->
          send(test, :gate_held)
          Process.sleep(:infinity)
        end)
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      Application.put_env(:engram, :seq_gate_wait_ms, wait)
    end)

    assert_receive :gate_held
    Application.put_env(:engram, :seq_gate_wait_ms, 50)
  end

  # Folder deletes commit one row at a time.
  defp delete_one_by_one do
    prev = Application.get_env(:engram, :folder_delete_chunk)
    Application.put_env(:engram, :folder_delete_chunk, 1)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:engram, :folder_delete_chunk, prev),
        else: Application.delete_env(:engram, :folder_delete_chunk)
    end)
  end

  defp assert_schema(name, structured) do
    {:ok, tool} = Tools.get(name)
    assert {:ok, _} = JSV.validate(structured, JSV.build!(tool.outputSchema))
  end

  describe "move_item" do
    test "moves a note, an attachment and a folder into a folder", ctx do
      put_note(ctx, "a.md")
      put_att(ctx, "pic.png")
      put_note(ctx, "Old/in.md")

      assert {:ok, _text, %{"results" => results} = payload} =
               move(ctx, ["a.md", "pic.png", "Old/"], "Archive/")

      assert Enum.map(results, & &1["kind"]) == ~w(note attachment folder)
      assert Enum.all?(results, & &1["ok"])

      assert Enum.map(results, & &1["to"]) ==
               ["Archive/a.md", "Archive/pic.png", "Archive/Old"]

      assert note?(ctx, "Archive/a.md") and note?(ctx, "Archive/Old/in.md")
      assert att?(ctx, "Archive/pic.png")
      refute note?(ctx, "a.md") or note?(ctx, "Old/in.md") or att?(ctx, "pic.png")
      assert_schema("move_item", payload)
    end

    test "one path takes a new name, a file or a folder", ctx do
      put_note(ctx, "a.md")
      put_note(ctx, "Old/in.md")
      assert {:ok, _, _} = move(ctx, ["a.md"], "B/c.md")
      assert {:ok, _, _} = move(ctx, ["Old"], "New")
      assert note?(ctx, "B/c.md") and note?(ctx, "New/in.md")
    end

    test "/ is the vault root", ctx do
      put_note(ctx, "Dir/a.md")
      assert {:ok, _, %{"results" => [%{"to" => "a.md"}]}} = move(ctx, ["Dir/a.md"], "/")
      assert note?(ctx, "a.md")
    end

    test "several paths to one name are refused, and nothing moves", ctx do
      put_note(ctx, "a.md")
      put_note(ctx, "b.md")
      assert {:error, {:invalid_arguments, msg}} = move(ctx, ["a.md", "b.md"], "Archive")
      assert msg =~ "Archive/"
      assert note?(ctx, "a.md") and note?(ctx, "b.md")
    end

    test "a taken path fails that item only, and overwrites nothing", ctx do
      for p <- ~w(a.md c.md Dir/a.md), do: put_note(ctx, p)

      assert {:ok, text, %{"results" => [bad, good]} = payload} =
               move(ctx, ["a.md", "c.md"], "Dir/")

      assert %{"ok" => false, "error_code" => "path_conflict"} = bad
      assert %{"ok" => true, "to" => "Dir/c.md"} = good
      assert text =~ "Failed:"
      assert note?(ctx, "a.md") and note?(ctx, "Dir/a.md") and note?(ctx, "Dir/c.md")
      assert_schema("move_item", payload)
    end

    test "a folder with a dot in its name is a folder, not a missing note", ctx do
      put_note(ctx, "1. Projects/in.md")

      assert {:ok, _, %{"results" => [%{"kind" => "folder"}]}} =
               move(ctx, ["1. Projects"], "Old/")

      assert note?(ctx, "Old/1. Projects/in.md")
    end

    test "a leading / is the vault root", ctx do
      put_note(ctx, "a.md")
      put_att(ctx, "pic.png")

      assert {:ok, _, %{"results" => [%{"to" => "B/a.md"}, %{"to" => "B/pic.png"}]}} =
               move(ctx, ["/a.md", "/pic.png"], "/B/")

      assert {:ok, _, %{"results" => [%{"to" => "c.png"}]}} = move(ctx, ["B/pic.png"], "/c.png")
      assert note?(ctx, "B/a.md") and att?(ctx, "c.png")
    end

    test "a file is not renamed to what looks like a folder", ctx do
      put_note(ctx, "a.md")
      put_note(ctx, "1. Projects/in.md")

      for to <- ["Archive", "1. Projects"] do
        assert {:error, {:invalid_arguments, msg}} = move(ctx, ["a.md"], to)
        assert msg =~ to <> "/"
      end

      assert note?(ctx, "a.md")
    end

    test "a dot in a folder's name does not make it a file name", ctx do
      put_note(ctx, "a.md")
      put_att(ctx, "pic.png")

      for from <- ["a.md", "pic.png"], to <- ["Archive v1.2", "2. Areas", "Arch."] do
        assert {:error, {:invalid_arguments, msg}} = move(ctx, [from], to)
        assert msg =~ to <> "/"
      end

      # Devices do not see a note without its .md.
      assert {:error, {:invalid_arguments, _}} = move(ctx, ["a.md"], "a.txt")
      assert note?(ctx, "a.md") and att?(ctx, "pic.png")

      assert {:ok, _, _} = move(ctx, ["a.md"], "v1.2 plan.md")
      assert {:ok, _, _} = move(ctx, ["pic.png"], "pic v1.2.jpeg")
      assert note?(ctx, "v1.2 plan.md") and att?(ctx, "pic v1.2.jpeg")
    end

    # Each of these passes for a note's name on some filesystem, but no device
    # opens it as the note: a hidden file, another extension, another format.
    test "a note keeps its own extension, spelled as devices read it", ctx do
      put_note(ctx, "a.md")

      for to <- ["b.md.", ".md", "Dir/.md", "b.\uFF4D\uFF44", "b.m\u200Bd", "b.canvas"] do
        assert {:error, {:invalid_arguments, _}} = move(ctx, ["a.md"], to)
      end

      assert note?(ctx, "a.md")
      assert {:ok, _, _} = move(ctx, ["a.md"], "/\u00FC \u00F1.md")
      assert note?(ctx, "\u00FC \u00F1.md")

      canvas = %{"path" => "b.canvas", "content" => "{}"}
      {:ok, _} = Notes.upsert_note(ctx.user, ctx.vault, canvas, actor: "api")
      assert {:error, {:invalid_arguments, _}} = move(ctx, ["b.canvas"], "b.md")
      assert {:ok, _, _} = move(ctx, ["b.canvas"], "c.canvas")
    end

    # `CrdtBridge.markdown_path?/1` and the plugin match ".md" by case: as
    # "b.MD" the note's live edits leave every read, and writes need no hash.
    test "a move cannot turn .md or .canvas into capitals", ctx do
      put_note(ctx, "a.md")
      assert {:error, {:invalid_arguments, _}} = move(ctx, ["a.md"], "b.MD")
      assert note?(ctx, "a.md")

      canvas = %{"path" => "a.canvas", "content" => "{}"}
      {:ok, _} = Notes.upsert_note(ctx.user, ctx.vault, canvas, actor: "api")
      assert {:error, {:invalid_arguments, _}} = move(ctx, ["a.canvas"], "b.Canvas")
      assert note?(ctx, "a.canvas")

      # One stored in capitals can still be renamed, and corrected.
      put_note(ctx, "Old.MD")
      assert {:ok, _, _} = move(ctx, ["Old.MD"], "New.MD")
      assert {:ok, _, _} = move(ctx, ["New.MD"], "New.md")
      assert note?(ctx, "New.md")
    end

    # Clients on an older tool list still call it.
    test "the retired rename_note keeps a note's extension too", ctx do
      put_note(ctx, "a.md")

      rename = fn from, to ->
        args = %{"old_path" => from, "new_path" => to}
        Handlers.handle("rename_note", ctx.user, ctx.vault, args)
      end

      for to <- ["b.MD", "b", "b.txt", "b.canvas", "Archive v1.2"] do
        assert {:error, {:invalid_arguments, msg}} = rename.("a.md", to)
        assert msg =~ "Nothing was renamed"
      end

      assert note?(ctx, "a.md")
      assert {:error, {:invalid_path, _}} = rename.("a.md", "../b.MD")
      assert {:ok, _, %{"new_path" => "Dir/b.md"}} = rename.("a.md", "Dir/b.md")
    end

    # A move into a folder keeps the whole name, however odd it is.
    test "a note with an odd stored name still moves between folders", ctx do
      rename = fn from, to ->
        args = %{"old_path" => from, "new_path" => to}
        Handlers.handle("rename_note", ctx.user, ctx.vault, args)
      end

      for name <- [".md", "a.md.", "b.m\u200Bd", "Old.MD", "Release 1.2", "plain"] do
        put_note(ctx, name)
        assert {:ok, _, _} = move(ctx, [name], "Dir/")
        assert {:ok, _, _} = rename.("Dir/" <> name, "Other/" <> name)
        assert note?(ctx, "Other/" <> name)
      end
    end

    test "an encoded path does not hide the extension it has", ctx do
      put_att(ctx, "pic.png")
      assert {:error, {:invalid_arguments, _}} = move(ctx, ["pic%2Epng"], "Archive")
      assert att?(ctx, "pic.png")
    end

    test "when every item fails the call fails, with the first item's code", ctx do
      assert {:error, {:note_not_found, msg}} = move(ctx, ["no.md"], "x.md")
      assert msg =~ "no.md"
      assert {:error, {:folder_not_found, _}} = move(ctx, ["Nope"], "X")
    end
  end

  describe "delete_item" do
    test "one restore_deleted undoes a mixed delete", ctx do
      put_note(ctx, "a.md")
      put_att(ctx, "pic.png")
      put_note(ctx, "Old/in.md")

      assert {:ok, text, %{"delete_op_id" => op} = payload} =
               delete(ctx, ["a.md", "pic.png", "Old/"], %{"recursive" => true})

      assert text =~ op
      assert_schema("delete_item", payload)
      refute note?(ctx, "a.md") or note?(ctx, "Old/in.md") or att?(ctx, "pic.png")

      assert {:ok, _, %{"notes" => 2, "attachments" => 1}} =
               Handlers.handle("restore_deleted", ctx.user, ctx.vault, %{"op_id" => op})

      assert note?(ctx, "a.md") and note?(ctx, "Old/in.md") and att?(ctx, "pic.png")
    end

    test "a folder with notes is refused without recursive, and keeps them", ctx do
      put_note(ctx, "Old/in.md")
      assert {:error, msg} = delete(ctx, ["Old"])
      assert msg =~ "recursive: true"
      assert note?(ctx, "Old/in.md")
    end

    test "the vault root is refused", ctx do
      put_note(ctx, "a.md")
      assert {:error, _} = delete(ctx, ["/"], %{"recursive" => true})
      assert note?(ctx, "a.md")
    end

    test "an absent file succeeds, says so, and offers no undo", ctx do
      assert {:ok, _, %{"results" => [%{"deleted" => false}], "delete_op_id" => nil}} =
               delete(ctx, ["gone.md"])
    end

    test "a folder with a dot in its name is deleted, not reported missing", ctx do
      put_note(ctx, "Releases/v1.2/in.md")

      assert {:ok, _, %{"results" => [%{"kind" => "folder", "deleted" => true, "notes" => 1}]}} =
               delete(ctx, ["Releases/v1.2"], %{"recursive" => true})

      refute note?(ctx, "Releases/v1.2/in.md")
    end

    test "an absent folder is not reported as deleted", ctx do
      put_note(ctx, "Meeting notes.md")

      assert {:ok, text, %{"results" => [%{"deleted" => false}], "delete_op_id" => nil}} =
               delete(ctx, ["Meeting notes"])

      assert text =~ "Nothing at: Meeting notes"
      assert note?(ctx, "Meeting notes.md")
    end

    test "a crash partway keeps the undo id of what was deleted", ctx do
      put_note(ctx, "a.md")
      put_note(ctx, "c.md")

      # Not a string: the controller refuses it, so here it stands for a crash.
      {{:ok, text, payload}, _log} =
        with_log(fn -> delete(ctx, ["a.md", :boom, "c.md"]) end)

      assert %{"delete_op_id" => op, "results" => [%{"ok" => true}, boom, rest]} = payload
      assert %{"ok" => false, "error_code" => "tool_error"} = boom
      assert %{"ok" => false, "error" => "Not tried" <> _} = rest
      assert text =~ op
      assert note?(ctx, "c.md")

      assert {:ok, _, %{"notes" => 1}} =
               Handlers.handle("restore_deleted", ctx.user, ctx.vault, %{"op_id" => op})
    end

    test "a busy vault partway keeps it too, and says to retry", ctx do
      put_note(ctx, "a.md")
      put_note(ctx, "b.md")
      hold_gate_after_first_write(ctx.vault.id)

      {{:ok, _, payload}, _log} = with_log(fn -> delete(ctx, ["a.md", "b.md"]) end)

      assert %{"delete_op_id" => op, "results" => [%{"ok" => true}, busy]} = payload
      assert is_binary(op)
      assert %{"ok" => false, "error_code" => "rate_limited"} = busy
      assert note?(ctx, "b.md")
    end

    test "a folder that stops halfway still tells how to undo that half", ctx do
      delete_one_by_one()
      for n <- ["a", "b", "c"], do: put_att(ctx, "Big/#{n}.png")
      {:ok, %{id: id}} = Attachments.get_attachment_meta(ctx.user, ctx.vault, "Big/b.png")

      # The database refuses the second chunk.
      Repo.query!("""
      CREATE FUNCTION test_fail_items() RETURNS trigger AS $$
      BEGIN
        IF NEW.id = '#{id}'::uuid AND NEW.deleted_at IS NOT NULL THEN
          RAISE EXCEPTION 'injected failure';
        END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!(
        "CREATE TRIGGER test_fail_items BEFORE UPDATE ON attachments " <>
          "FOR EACH ROW EXECUTE FUNCTION test_fail_items()"
      )

      {{:error, {:tool_error, msg}}, _log} =
        with_log(fn -> delete(ctx, ["Big"], %{"recursive" => true}) end)

      assert msg =~ "Stopped at Big"
      assert [_, op] = Regex.run(~r/op_id (\S+)/, msg)
      refute att?(ctx, "Big/a.png")
      assert att?(ctx, "Big/b.png")

      assert {:ok, _, %{"attachments" => 1}} =
               Handlers.handle("restore_deleted", ctx.user, ctx.vault, %{"op_id" => op})

      assert att?(ctx, "Big/a.png")
    end

    test "a crash after a half deleted folder keeps that folder's undo id", ctx do
      delete_one_by_one()
      put_note(ctx, "A/n.md")
      put_att(ctx, "A/a.png")
      put_att(ctx, "A/x.png")
      put_att(ctx, "C/z.png")

      # B/x.png cannot be healed (attachment_heal_conflict_test), so the
      # delete of B answers a conflict after B/a.png is gone.
      {:ok, {:ok, 1}} =
        Repo.with_tenant(ctx.user.id, fn ->
          Notes.rename_folder_uncascaded(ctx.user, ctx.vault, "A", "B")
        end)

      {:ok, %{id: other}} = Attachments.get_attachment_meta(ctx.user, ctx.vault, "C/z.png")
      {:ok, key} = Engram.Crypto.dek_filter_key(ctx.user)

      Repo.query!(
        "UPDATE attachments SET path_hmac = $2, folder_ref_stamp = NULL WHERE id = $1",
        [Ecto.UUID.dump!(other), Engram.Crypto.hmac_field(key, "B/x.png")]
      )

      {{:error, error}, _log} =
        with_log(fn -> delete(ctx, ["B", :boom], %{"recursive" => true}) end)

      refute att?(ctx, "B/a.png")
      assert [_, op] = Regex.run(~r/op_id (\S+)/, Engram.MCP.ToolError.message(error))

      assert {:ok, _, %{"attachments" => 1}} =
               Handlers.handle("restore_deleted", ctx.user, ctx.vault, %{"op_id" => op})
    end

    test "a busy vault on a folder says when to retry, and is not logged as an error", ctx do
      put_att(ctx, "Big/a.png")
      hold_gate(ctx.vault.id)

      {{:error, error}, log} =
        with_log(fn -> delete(ctx, ["Big"], %{"recursive" => true}) end)

      assert {:rate_limited, msg, %{"engram.page/retry_after_s" => 2}} = error
      assert msg =~ "retry in 2 seconds"
      refute log =~ "[error]"
      assert att?(ctx, "Big/a.png")
    end

    test "a crash on the first path is the call's own", ctx do
      assert_raise FunctionClauseError, fn -> delete(ctx, [:boom, "a.md"]) end
    end

    test "a client cannot choose the op id", ctx do
      put_note(ctx, "a.md")
      mine = Ecto.UUID.generate()

      assert {:ok, _, %{"delete_op_id" => op}} = delete(ctx, ["a.md"], %{"op_id" => mine})
      assert op != mine
    end
  end

  test "batches outside 1 to 20 are refused", ctx do
    too_many = for i <- 1..21, do: "n#{i}.md"
    assert {:error, {:invalid_arguments, _}} = delete(ctx, too_many)
    assert {:error, {:invalid_arguments, _}} = delete(ctx, [])
    assert {:error, {:invalid_arguments, _}} = move(ctx, [], "X/")
  end
end
