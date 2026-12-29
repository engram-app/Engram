defmodule Engram.Links.PropertyRenameTest do
  @moduledoc """
  A rename updates the links in a note's properties (Engram#3231), and nothing
  else of them. End to end, as `Engram.Links.CanvasRenameTest`.
  """
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.LinkRenameHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Fixtures, Folders, Links, Notes}
  alias Engram.Links.{NoteLink, Rewriter}
  alias Engram.Notes.{CrdtBridge, CrdtRegistry}
  alias Yex.Sync.SharedDoc

  setup do
    tenant!()
  end

  defp note!(ctx, path, text) do
    note = write!(ctx, path, text)
    extract!(ctx, note)
    note
  end

  defp put!(doc, key, json), do: Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), key, json)

  test "text and list properties follow a rename; every other byte stays", ctx do
    write!(ctx, "Old.md", "# t")

    note =
      note!(ctx, "N.md", """
      ---
      zeta: 1.50
      up: "[[Old#Part|shown]]"
      flag: true
      related:
        - "[[Keep]]"
        - "[[Old]]"
        - plain
        - 007
      md: "[x](Old.md)"
      about: "see [[Old]] there"
      alpha: "2026-01-02"
      deep:
        by: "[[Old]]"
        n: 3
      ---
      [[Old]] é𝄞 [[Old]]
      """)

    before = text!(ctx, note)
    {order, _values} = CrdtBridge.frontmatter_of(doc!(ctx, note))
    rename!(ctx, "Old.md", "New one.md")

    assert text!(ctx, note) ==
             before
             |> String.replace("[[Old", "[[New one")
             |> String.replace("(Old.md)", "(New%20one.md)")
             |> String.replace("see [[New one]] there", "see [[Old]] there")

    assert {^order, _} = CrdtBridge.frontmatter_of(doc!(ctx, note))
  end

  test "a note whose only link is a property is found, twice in a row", ctx do
    write!(ctx, "Old.md", "# t")
    note = note!(ctx, "N.md", ~s(---\nup: "[[Old]]"\n---\n))

    rename!(ctx, "Old.md", "Mid.md")
    assert text!(ctx, note) =~ "[[Mid]]"
    rename!(ctx, "Mid.md", "End.md")
    assert text!(ctx, note) =~ "[[End]]"
  end

  test "a folder rename moves a full path", %{user: user, vault: vault} = ctx do
    write!(ctx, "docs/A.md", "# a")
    note = note!(ctx, "N.md", ~s(---\nup: ["[[docs/A]]", "[[A]]"]\n---\n))

    {:ok, _} = Folders.rename(user, vault, "docs", "archive")
    settle!()

    assert {_, %{"up" => ~s(["[[archive/A]]","[[A]]"])}} =
             CrdtBridge.frontmatter_of(doc!(ctx, note))
  end

  test "a property is a backlink, the same stored and read", %{user: user, vault: vault} = ctx do
    target = write!(ctx, "T.md", "# t")
    note = note!(ctx, "N.md", ~s(---\nup: "[[T#H]]"\n---\n[[T]]))

    sources = Links.backlinks_for_note(user, target.id)
    assert Enum.map(sources, & &1.source_note_id) == [note.id, note.id]

    {:ok, read} = Notes.get_note(user, vault, "N.md")
    stored = Links.links_for_notes(user, [note.id])[note.id]
    assert Links.links_for_notes(user, [read])[note.id] == stored
    assert [%{target_text: "T", anchor: "H"}, %{target_text: "T", anchor: nil}] = stored
  end

  test "a second run changes nothing", %{user: user, vault: vault} = ctx do
    renamed = write!(ctx, "Old.md", "# t")
    note = note!(ctx, "N.md", ~s(---\nup: "[[Old]]"\n---\n[[Old]]))
    rename!(ctx, "Old.md", "Fresh.md")
    after_first = {text!(ctx, note), tail_count(note)}

    {:ok, target} = Rewriter.build_target(user, vault, :note, renamed.id, "Old.md")
    assert {:ok, :noop} = Rewriter.rewrite_source_note(user, vault, note.id, target)
    assert {text!(ctx, note), tail_count(note)} == after_first
  end

  # Such a note has no row for the property, so the copies in the text are more
  # than the rows. The body link must not wait for that.
  test "a note last read before properties counted: body and property both follow", ctx do
    write!(ctx, "Old.md", "# t")
    note = note!(ctx, "N.md", ~s(---\nup: "[[Old]]"\n---\n[[Old]]))

    {1, _} =
      Repo.delete_all(
        from(l in NoteLink, where: l.source_note_id == ^note.id and l.position == 0),
        skip_tenant_check: true
      )

    rename!(ctx, "Old.md", "Fresh.md")
    assert text!(ctx, note) == ~s(---\nup: '[[Fresh]]'\n---\n[[Fresh]])
  end

  test "a row stored before notes had CRDT state", %{user: user, vault: vault} = ctx do
    write!(ctx, "Old.md", "# t")
    text = ~s(---\nup: "[[Old]]"\nn: 1.50\n---\n[[Old]])
    note = Fixtures.insert_note!(user, vault, %{path: "L.md", content: text})
    extract!(ctx, note)

    rename!(ctx, "Old.md", "Fresh.md")

    text = text!(ctx, note)
    assert text =~ "up: '[[Fresh]]'\n"
    assert text =~ "---\n[[Fresh]]"
  end

  test "a note open in a live room gets the change there", %{user: user, vault: vault} = ctx do
    write!(ctx, "Old.md", "# t")
    note = note!(ctx, "N.md", ~s(---\nup: "[[Old]]"\n---\n[[Old]]))

    {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, note.id)
    Sandbox.allow(Repo, self(), room)
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

    rename!(ctx, "Old.md", "Fresh.md")

    assert room |> SharedDoc.get_doc() |> CrdtBridge.project_doc() ==
             ~s(---\nup: '[[Fresh]]'\n---\n[[Fresh]])
  end

  describe "someone edits the note at the same moment" do
    setup ctx do
      write!(ctx, "Old.md", "# t")
      note = note!(ctx, "N.md", ~s(---\nup: "[[Old]]"\nmine: a\n---\n[[Old]] words))

      # Taken before the rename and edited offline.
      device = device_copy(ctx, note)
      %{note: note, device: device}
    end

    test "their edit of another property survives", %{note: note, device: device} = ctx do
      put!(device, "mine", ~s("typed offline"))
      rename!(ctx, "Old.md", "Fresh.md")
      sync!(ctx, device, note)

      assert text!(ctx, note) ==
               ~s(---\nup: '[[Fresh]]'\nmine: typed offline\n---\n[[Fresh]] words)
    end

    test "a property they removed stays removed", %{note: note, device: device} = ctx do
      Yex.Map.delete(Yex.Doc.get_map(device, "frontmatter"), "up")
      Yex.Array.delete(Yex.Doc.get_array(device, "frontmatter_order"), 0)
      rename!(ctx, "Old.md", "Fresh.md")
      sync!(ctx, device, note)

      assert text!(ctx, note) == "---\nmine: a\n---\n[[Fresh]] words"
    end

    # The property is one value: theirs wins whole, and the repair their edit
    # queues then changes the old link inside it.
    test "their edit of the same property wins, then its link follows", ctx do
      %{note: note, device: device} = ctx
      put!(device, "up", ~s(["[[Old]]","my words"]))
      rename!(ctx, "Old.md", "Fresh.md")

      server = doc!(ctx, note)
      :ok = Yex.apply_update(server, Yex.encode_state_as_update!(device))
      assert {_, %{"up" => ~s(["[[Old]]","my words"])}} = CrdtBridge.frontmatter_of(server)

      sync!(ctx, device, note)

      assert {_, %{"up" => ~s(["[[Fresh]]","my words"])}} =
               CrdtBridge.frontmatter_of(doc!(ctx, note))
    end
  end
end
