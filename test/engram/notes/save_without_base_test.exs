defmodule Engram.Notes.SaveWithoutBaseTest do
  @moduledoc """
  A whole-note save that names no `base_hash`, while the note's newest edits
  still wait in the update log. Reads already serve those edits, so the saved
  text usually holds them: they must not go in a second time (#3478, #2373).
  An edit the saved text does not hold stays, once.
  """
  # async: false because the tests start rooms and swap the :key_provider.
  use Engram.DataCase, async: false

  alias Engram.{Crypto, LinkRenameHelpers, LostKey, Notes}
  alias Engram.Notes.{CrdtBridge, CrdtPersistence, CrdtRegistry}

  @path "a.md"
  @stored "# Title\n\nfirst line\n\nlast line\n"

  setup do
    LinkRenameHelpers.tenant!()
  end

  defp note!(ctx, content \\ @stored), do: LinkRenameHelpers.write!(ctx, @path, content)

  # A device edits the note's current body to `body`; the change waits in the log.
  defp type!(%{user: user, vault: vault} = ctx, note, body) do
    device = LinkRenameHelpers.doc!(ctx, note)
    before = Yex.encode_state_vector!(device)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(device, CrdtBridge.text_name()), body)
    append!(user, vault, note, device, Yex.encode_state_as_update!(device, before))
  end

  defp append!(user, vault, note, doc, update) do
    ids = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
    CrdtPersistence.update_v1(ids, update, note.id, doc)
  end

  defp save(%{user: user, vault: vault}, content, path \\ @path) do
    attrs = %{"path" => path, "content" => content}
    Notes.upsert_note(user, vault, attrs, actor: "sync")
  end

  defp saved!(ctx, note, content, path \\ @path) do
    assert {:ok, _} = save(ctx, content, path)
    LinkRenameHelpers.text!(ctx, note)
  end

  describe "the saved text holds the waiting edit" do
    test "after a link rewrite", ctx do
      LinkRenameHelpers.write!(ctx, "n1.md", "# target\n")
      source = LinkRenameHelpers.write!(ctx, "s.md", "See [[n1]] and ![[n1|x]].\n")
      LinkRenameHelpers.extract!(ctx, source)

      for {from, to} <- [{"n1", "q/n1"}, {"q/n1", "q/n2"}, {"q/n2", "q/n3"}, {"q/n3", "q/n4"}] do
        LinkRenameHelpers.rename!(ctx, from <> ".md", to <> ".md")
      end

      assert LinkRenameHelpers.tail_count(source) > 0
      served = LinkRenameHelpers.text!(ctx, source)
      assert served =~ "[[n4]]"

      sent = served <> "More.\n"
      assert saved!(ctx, source, sent, "s.md") == sent
    end

    test "one waiting edit, saved as served", ctx do
      note = note!(ctx)
      served = @stored <> "typed\n"
      type!(ctx, note, served)
      assert saved!(ctx, note, served) == served
    end

    test "several waiting edits, then a changed text", ctx do
      note = note!(ctx)
      one = String.replace(@stored, "first line", "first typed line")
      two = one <> "end 😀\n"
      three = String.replace(two, "# Title\n", "# Title 😀 new\n")
      for body <- [one, two, three], do: type!(ctx, note, body)

      sent = String.replace(three, "last line", "last changed line")
      assert saved!(ctx, note, sent) == sent
    end

    test "edits typed one character at a time, changed on both sides", ctx do
      note = note!(ctx)

      Enum.reduce(String.graphemes("word"), "first ", fn char, typed ->
        typed = typed <> char
        type!(ctx, note, String.replace(@stored, "first line", typed <> " line"))
        typed
      end)

      sent = "# Title changed\n\nfirst word line\n\nlast\n"
      assert saved!(ctx, note, sent) == sent
    end

    test "a text shortened elsewhere", ctx do
      note = note!(ctx)
      type!(ctx, note, @stored <> "typed\n")
      sent = "first line\n\nlast line\ntyped\n"
      assert saved!(ctx, note, sent) == sent
    end

    test "a text that is only the waiting edit", ctx do
      note = note!(ctx)
      type!(ctx, note, String.replace(@stored, "first line\n", "first line\ntyped words\n"))
      assert saved!(ctx, note, "typed words\n") == "typed words\n"
    end

    test "text added inside the waiting edit", ctx do
      note = note!(ctx)
      type!(ctx, note, @stored <> "typed on the phone\n")
      sent = @stored <> "typed quickly on the phone\n"
      assert saved!(ctx, note, sent) == sent
    end

    test "a waiting deletion stays deleted", ctx do
      note = note!(ctx)
      type!(ctx, note, String.replace(@stored, "first line\n\n", "") <> "typed\n")
      sent = "# New title\n\nlast line\ntyped\n"
      assert saved!(ctx, note, sent) == sent
    end

    test "with properties", ctx do
      stored = "---\ntags:\n  - a\n---\n" <> @stored
      note = note!(ctx, stored)
      type!(ctx, note, @stored <> "typed\n")
      sent = "---\ntags:\n  - b\n---\n" <> @stored <> "typed\nmore\n"
      assert saved!(ctx, note, sent) == sent
    end

    test "with CRLF line ends in the save", ctx do
      note = note!(ctx)
      served = @stored <> "typed\n"
      type!(ctx, note, served)
      sent = served <> "more\n"
      assert saved!(ctx, note, String.replace(sent, "\n", "\r\n")) == sent
    end

    test "with a live room open", %{user: user, vault: vault} = ctx do
      note = note!(ctx)
      served = @stored <> "typed\n"
      type!(ctx, note, served)
      {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, note.id)
      sent = String.replace(served, "first line", "first changed line")

      assert saved!(ctx, note, sent) == sent
      assert room_body(room, sent) == sent
    end

    test "a device that made the edit offline ends on the same text", ctx do
      note = note!(ctx)
      served = @stored <> "typed\n"
      type!(ctx, note, served)
      device = LinkRenameHelpers.device_copy(ctx, note)
      sent = String.replace(served, "first line", "first changed line")
      assert saved!(ctx, note, sent) == sent

      # The device sends all it holds again, then takes what the server holds.
      append!(ctx.user, ctx.vault, note, device, Yex.encode_state_as_update!(device))
      server = Yex.encode_state_as_update!(LinkRenameHelpers.doc!(ctx, note))
      :ok = Yex.apply_update(device, server)

      assert CrdtBridge.body_of(device) == sent
      assert LinkRenameHelpers.text!(ctx, note) == sent
    end
  end

  describe "the saved text does not hold a waiting edit" do
    test "the edit stays, once", ctx do
      note = note!(ctx)
      type!(ctx, note, @stored <> "typed\n")
      sent = String.replace(@stored, "first line", "first changed line")
      assert saved!(ctx, note, sent) == sent <> "typed\n"
    end

    test "it holds the first edit and never saw the second", ctx do
      note = note!(ctx)
      seen = String.replace(@stored, "first line", "first typed line")
      type!(ctx, note, seen)
      type!(ctx, note, seen <> "unseen\n")
      sent = String.replace(seen, "# Title", "# New title")
      assert saved!(ctx, note, sent) == sent <> "unseen\n"
    end

    # The same words elsewhere in the note are no sign that the edit was seen.
    test "a box ticked in a list of like lines stays ticked", ctx do
      item = "- [ ] water the plants in the kitchen\n"
      ticked = "- [x] water the plants in the kitchen\n"
      note = note!(ctx, "start\n" <> item <> ticked <> item <> item)
      type!(ctx, note, "start\n" <> item <> ticked <> item <> ticked)

      assert saved!(ctx, note, "begin\n" <> item <> ticked <> item <> item) ==
               "begin\n" <> item <> ticked <> item <> ticked
    end

    test "a repeated character is not taken for the edit", ctx do
      note = note!(ctx, "abb")
      type!(ctx, note, "abbb")
      assert saved!(ctx, note, "abbc") |> String.graphemes() |> Enum.count(&(&1 == "b")) == 3
    end

    test "an emptied note keeps the edit, once", ctx do
      note = note!(ctx)
      type!(ctx, note, @stored <> "typed\n")
      assert saved!(ctx, note, "") == "typed\n"
    end
  end

  test "a canvas card in the log is not doubled", %{user: user, vault: vault} = ctx do
    card = fn id, x ->
      %{
        "id" => id,
        "type" => "text",
        "text" => id,
        "x" => x,
        "y" => 0,
        "width" => 9,
        "height" => 9
      }
    end

    board = &Jason.encode!(%{"nodes" => &1, "edges" => []})
    note = LinkRenameHelpers.write!(ctx, "b.canvas", board.([card.("one", 0)]))
    device = LinkRenameHelpers.doc!(ctx, note)
    before = Yex.encode_state_vector!(device)
    CrdtBridge.ingest_for(device, board.([card.("one", 0), card.("two", 20)]), "b.canvas")
    append!(user, vault, note, device, Yex.encode_state_as_update!(device, before))

    sent = board.([card.("one", 5), card.("two", 20), card.("three", 40)])
    assert {:ok, _} = save(ctx, sent, "b.canvas")
    shown = ctx |> LinkRenameHelpers.doc!(note) |> CrdtBridge.project("b.canvas")
    assert Jason.decode!(shown)["nodes"] == Jason.decode!(sent)["nodes"]
  end

  # Every load of the key, lost in turn: the save is right or it is refused with
  # an error to retry, and the retry is right.
  test "a lost key never doubles the text" do
    LostKey.use_kms()
    Mox.set_mox_global()
    LostKey.kms_works()
    served = @stored <> "typed\n"
    sent = served <> "more\n"

    replies =
      LostKey.each_lost_key_load(
        fn {ctx, _note} -> ctx.user end,
        :once,
        fn _n ->
          ctx = LinkRenameHelpers.tenant!()
          note = note!(ctx)
          type!(ctx, note, served)
          {ctx, note}
        end,
        fn {ctx, _note} -> save(ctx, sent) end,
        fn _n, {ctx, note}, reply ->
          text = LinkRenameHelpers.text!(ctx, note)

          # A key lost after the commit fails the reply, not the save.
          case reply do
            {:ok, _} ->
              assert text == sent

            {:raised, reason} ->
              assert {true, text in [served, sent], reason} ==
                       {Crypto.transient_dek_error?(reason), true, reason}

            {:error, reason} ->
              assert {true, served, reason} == {Crypto.transient_dek_error?(reason), text, reason}
          end

          assert saved!(ctx, note, sent) == sent
        end
      )

    assert match?({:ok, _}, List.last(replies))
    assert Enum.any?(replies, &(not match?({:ok, _}, &1)))
  end

  # The save reaches an open room by message: wait for it.
  defp room_body(room, want, tries \\ 50) do
    body = room |> Yex.Sync.SharedDoc.get_doc() |> CrdtBridge.body_of()

    if body == want or tries == 0 do
      body
    else
      Process.sleep(20)
      room_body(room, want, tries - 1)
    end
  end
end
