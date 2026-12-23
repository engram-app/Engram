defmodule Engram.MCP.ItemsTest do
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Notes}
  alias Engram.MCP.{Handlers, Items, Tools}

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

  defp move(ctx, pairs) do
    items = for {from, to} <- pairs, do: %{"from" => from, "to" => to}
    Items.move(ctx.user, ctx.vault, %{"items" => items})
  end

  defp delete(ctx, paths, extra \\ %{}),
    do: Items.delete(ctx.user, ctx.vault, Map.put(extra, "paths", paths))

  defp assert_schema(name, structured) do
    {:ok, tool} = Tools.get(name)
    assert {:ok, _} = JSV.validate(structured, JSV.build!(tool.outputSchema))
  end

  describe "move_item" do
    test "moves a note, an attachment and a folder in one call", ctx do
      put_note(ctx, "a.md")
      put_att(ctx, "pic.png")
      put_note(ctx, "Old/in.md")

      assert {:ok, _text, %{"results" => results} = payload} =
               move(ctx, [{"a.md", "B/a.md"}, {"pic.png", "Pics/"}, {"Old", "New"}])

      assert Enum.map(results, & &1["kind"]) == ~w(note attachment folder)
      assert Enum.all?(results, & &1["ok"])
      assert Enum.map(results, & &1["to"]) == ["B/a.md", "Pics/pic.png", "New"]
      assert note?(ctx, "B/a.md") and note?(ctx, "New/in.md") and att?(ctx, "Pics/pic.png")
      refute note?(ctx, "a.md") or note?(ctx, "Old/in.md") or att?(ctx, "pic.png")
      assert_schema("move_item", payload)
    end

    test "a taken path fails that item only, and overwrites nothing", ctx do
      for p <- ~w(a.md b.md c.md), do: put_note(ctx, p)

      assert {:ok, text, %{"results" => [bad, good]} = payload} =
               move(ctx, [{"a.md", "b.md"}, {"c.md", "d.md"}])

      assert %{"ok" => false, "error_code" => "path_conflict"} = bad
      assert %{"ok" => true, "to" => "d.md"} = good
      assert text =~ "Failed:"
      assert note?(ctx, "a.md") and note?(ctx, "b.md") and note?(ctx, "d.md")
      assert_schema("move_item", payload)
    end

    test "when every item fails the call fails, with the first item's code", ctx do
      assert {:error, {:note_not_found, msg}} = move(ctx, [{"no.md", "x.md"}])
      assert msg =~ "no.md"
      assert {:error, {:folder_not_found, _}} = move(ctx, [{"Nope", "X"}])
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
    assert {:error, {:invalid_arguments, _}} = move(ctx, [])
  end
end
