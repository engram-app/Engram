defmodule Engram.Trash.ItemsTest do
  @moduledoc """
  The Trash page's two operations: `Trash.Items.list/3` shows what a vault's
  trash holds, `Folders.restore_item/4` brings one of them back.
  """
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Engram.{Attachments, Folders, Notes, Repo, Trash}
  alias Engram.Attachments.Attachment
  alias Engram.Notes.Note
  alias Engram.Trash.Items

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put_note(user, vault, path, content \\ "body") do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  defp put_att(user, vault, path) do
    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes of " <> path)
      })

    att
  end

  # As the web app and the plugin delete: no undo id.
  defp trash_note(user, vault, path) do
    note = put_note(user, vault, path)
    :ok = Notes.delete_note(user, vault, path)
    note
  end

  defp trash_att(user, vault, path, opts \\ []) do
    att = put_att(user, vault, path)
    :ok = Attachments.delete_attachment(user, vault, path, opts)
    att
  end

  defp update_row!(schema, id, set) do
    {1, _} =
      Repo.update_all(from(r in schema, where: r.id == ^id), [set: set], skip_tenant_check: true)
  end

  defp aged!(schema, id, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds, :second)
    at = if schema == Attachment, do: DateTime.truncate(at, :second), else: at
    update_row!(schema, id, deleted_at: at)
    at
  end

  defp list!(user, vault, opts \\ []) do
    {:ok, page} = Items.list(user, vault, opts)
    page
  end

  defp paths(page), do: Enum.map(page.items, & &1.path)

  @day 86_400

  describe "list/3" do
    test "notes and attachments, newest first, each with when it goes", ctx do
      %{user: user, vault: vault} = ctx
      old = trash_note(user, vault, "Docs/old.md")
      att = trash_att(user, vault, "Docs/pic.png", op_id: Ecto.UUID.generate())
      new = trash_note(user, vault, "new.md")
      put_note(user, vault, "live.md")
      Trash.put_switch_at(~U[2020-01-01 00:00:00Z])
      days = Engram.Billing.trash_retention_days(user)

      old_at = aged!(Note, old.id, 3 * @day)
      att_at = aged!(Attachment, att.id, 2 * @day)
      aged!(Note, new.id, 60)

      page = list!(user, vault)
      assert paths(page) == ["new.md", "Docs/pic.png", "Docs/old.md"]
      assert page.next_cursor == nil
      assert page.retention_days == days

      assert [_, pic, last] = page.items
      assert %{kind: :attachment, readable: true} = pic
      assert pic.id == att.id
      assert DateTime.compare(pic.expires_at, DateTime.add(att_at, days, :day)) == :eq
      assert %{kind: :note, readable: true} = last
      assert DateTime.compare(last.expires_at, DateTime.add(old_at, days, :day)) == :eq
    end

    test "pages through both kinds without a gap or a repeat, also on equal times", ctx do
      %{user: user, vault: vault} = ctx
      at = DateTime.utc_now(:second)

      expected =
        for i <- 1..3 do
          n = trash_note(user, vault, "n#{i}.md")
          a = trash_att(user, vault, "a#{i}.png")
          update_row!(Note, n.id, deleted_at: %{at | microsecond: {0, 6}})
          update_row!(Attachment, a.id, deleted_at: at)
          ["n#{i}.md", "a#{i}.png"]
        end

      seen =
        Stream.unfold("", fn
          nil ->
            nil

          cursor ->
            page = list!(user, vault, limit: 2, cursor: cursor)
            assert length(page.items) <= 2
            {paths(page), page.next_cursor}
        end)
        |> Enum.to_list()

      assert length(seen) == 3
      assert seen |> List.flatten() |> Enum.sort() == expected |> List.flatten() |> Enum.sort()
    end

    test "a cursor from another vault is refused", %{user: user, vault: vault} do
      for i <- 1..2, do: trash_note(user, vault, "n#{i}.md")
      %{next_cursor: cursor} = list!(user, vault, limit: 1)
      assert is_binary(cursor)

      assert {:error, :invalid_cursor} =
               Items.list(user, insert(:vault, user: user), cursor: cursor)
    end

    test "only this vault's and this user's", %{user: user, vault: vault} do
      trash_note(user, vault, "mine.md")
      trash_note(user, insert(:vault, user: user), "other-vault.md")
      {:ok, stranger} = Engram.Fixtures.user_with_dek_fixture()
      trash_note(stranger, insert(:vault, user: stranger), "stranger.md")

      assert paths(list!(user, vault)) == ["mine.md"]
      assert %{items: []} = list!(stranger, vault)
    end

    test "a rename or move leaves nothing in the trash", %{user: user, vault: vault} do
      put_note(user, vault, "a.md")
      {:ok, _} = Notes.rename_note(user, vault, "a.md", "b.md")
      put_att(user, vault, "a.png")
      {:ok, _} = Attachments.move_attachment(user, vault, "a.png", "b.png")

      assert %{items: []} = list!(user, vault)
    end

    test "leaves out what can no longer come back", %{user: user, vault: vault} do
      days = Engram.Billing.trash_retention_days(user)
      Trash.put_switch_at(~U[2020-01-01 00:00:00Z])

      late = trash_note(user, vault, "late.md")
      aged!(Note, late.id, days * @day + 60)
      emptied = trash_note(user, vault, "emptied.md")
      update_row!(Note, emptied.id, content_hash: "")
      reaped = trash_att(user, vault, "reaped.png")
      update_row!(Attachment, reaped.id, blob_gc_claimed_at: DateTime.utc_now(:second))
      # No undo id: its stored file lasts one day.
      plain = trash_att(user, vault, "plain.png")
      aged!(Attachment, plain.id, @day + 60)

      assert %{items: []} = list!(user, vault)
      assert {:error, :expired} = Folders.restore_item(user, vault, :note, late.id)
      assert {:error, :not_found} = Folders.restore_item(user, vault, :note, emptied.id)
      assert {:error, :not_found} = Folders.restore_item(user, vault, :attachment, reaped.id)
      assert {:error, :expired} = Folders.restore_item(user, vault, :attachment, plain.id)
    end

    test "an attachment deleted without an undo id goes after a day", ctx do
      %{user: user, vault: vault} = ctx
      att = trash_att(user, vault, "plain.png")
      at = aged!(Attachment, att.id, 3600)

      assert %{items: [item]} = list!(user, vault)
      assert DateTime.compare(item.expires_at, DateTime.add(at, 1, :day)) == :eq
    end

    test "a row that cannot be read is listed as such, and the rest stay readable", ctx do
      %{user: user, vault: vault} = ctx
      trash_note(user, vault, "fine.md")
      note = trash_note(user, vault, "bad.md")
      att = trash_att(user, vault, "bad.png")
      # A key version this server never had, as on rows from before #3221.
      for {schema, id} <- [{Note, note.id}, {Attachment, att.id}],
          do:
            update_row!(schema, id,
              path_ciphertext: :crypto.strong_rand_bytes(40),
              name_ciphertext: :crypto.strong_rand_bytes(40)
            )

      page = list!(user, vault)
      assert [%{path: "fine.md"}] = Enum.filter(page.items, & &1.readable)

      assert [%{path: nil}, %{path: nil}] = bad = Enum.reject(page.items, & &1.readable)
      assert MapSet.new(bad, & &1.id) == MapSet.new([note.id, att.id])

      assert {:error, :unreadable} = Folders.restore_item(user, vault, :note, note.id)
      assert {:error, :unreadable} = Folders.restore_item(user, vault, :attachment, att.id)
    end
  end

  describe "restore_item/4" do
    test "a note comes back with its text, its folder too", %{user: user, vault: vault} do
      note = put_note(user, vault, "Docs/Deep/n.md", "hello")
      {:ok, _} = Folders.delete(user, vault, "Docs", recursive: true)
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/Deep/n.md")

      assert {:ok, "Docs/Deep/n.md"} = Folders.restore_item(user, vault, :note, note.id)
      assert {:ok, %{content: "hello", id: id}} = Notes.get_note(user, vault, "Docs/Deep/n.md")
      assert id == note.id
      assert %{items: []} = list!(user, vault)
      assert {:error, :not_found} = Folders.restore_item(user, vault, :note, note.id)
    end

    test "an attachment comes back", %{user: user, vault: vault} do
      att = trash_att(user, vault, "Docs/a.png")
      assert {:ok, "Docs/a.png"} = Folders.restore_item(user, vault, :attachment, att.id)
      assert {:ok, [%{path: "Docs/a.png"}]} = Attachments.list_attachments(user, vault)
      assert %{items: []} = list!(user, vault)
    end

    test "one of a folder deleted by an AI app leaves the rest to its undo", ctx do
      %{user: user, vault: vault} = ctx
      one = put_note(user, vault, "Docs/one.md")
      put_note(user, vault, "Docs/two.md")
      op = Ecto.UUID.generate()
      {:ok, _} = Folders.delete(user, vault, "Docs", recursive: true, op_id: op)

      assert {:ok, "Docs/one.md"} = Folders.restore_item(user, vault, :note, one.id)
      assert ["Docs/two.md"] = paths(list!(user, vault))
      assert {:ok, %{notes: 1, skipped: []}} = Folders.restore_op(user, vault, op)
    end

    test "never overwrites what now has the path", %{user: user, vault: vault} do
      note = trash_note(user, vault, "n.md")
      put_note(user, vault, "n.md", "newer")
      att = trash_att(user, vault, "a.png")
      put_att(user, vault, "a.png")

      assert {:error, :path_taken} = Folders.restore_item(user, vault, :note, note.id)
      assert {:error, :path_taken} = Folders.restore_item(user, vault, :attachment, att.id)
      assert {:ok, %{content: "newer"}} = Notes.get_note(user, vault, "n.md")
      assert length(list!(user, vault).items) == 2
    end

    test "respects the plan's note limit", %{user: user, vault: vault} do
      # Before any write, so no cached lookup predates it.
      insert(:user_limit_override, user: user, key: "notes_cap", value: %{"v" => 1})
      note = trash_note(user, vault, "n.md")
      put_note(user, vault, "live.md")

      assert {:error, {:limit_reached, :notes_cap, 1, 1}} =
               Folders.restore_item(user, vault, :note, note.id)

      assert ["n.md"] = paths(list!(user, vault))
    end

    test "not another user's, nor through another vault", %{user: user, vault: vault} do
      note = trash_note(user, vault, "n.md")
      att = trash_att(user, vault, "a.png")
      {:ok, stranger} = Engram.Fixtures.user_with_dek_fixture()
      theirs = insert(:vault, user: stranger)
      mine = insert(:vault, user: user)

      for {u, v} <- [{stranger, theirs}, {stranger, vault}, {user, mine}] do
        assert {:error, :not_found} = Folders.restore_item(u, v, :note, note.id)
        assert {:error, :not_found} = Folders.restore_item(u, v, :attachment, att.id)
      end
    end
  end
end
