defmodule Engram.Notes.BodyWriteTest do
  @moduledoc """
  B3 of "store the note body once" (#3038): with `:body_write_stop` AND
  `:body_from_state` on, a save of a note whose CRDT state gives its text
  back stores a `BodyStamp` in `content_ct` instead of the text. Every
  writer goes through `BodyWrite.store/3`, every reader keeps serving the
  right text whatever the switches say later, and a row that cannot be read
  is an error, never blank or old text.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import ExUnit.CaptureLog

  alias Engram.Accounts.Export.Contents
  alias Engram.{Crypto, Notes, Repo, ServiceConfig}
  alias Engram.Crypto.{Envelope, HMAC, UserDekRotation}

  alias Engram.Notes.{
    BodyDriftAudit,
    BodyShadow,
    BodyStamp,
    BodyWrite,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtRegistry,
    DriftedBody,
    Note,
    NoteBody,
    Revision,
    Revisions
  }

  @text "---\ntitle: Once\n---\nthe body stored once\n"

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "BodyWrite", Ecto.UUID.generate())

    me = self()
    id = "body-write-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:engram, :notes, :body_write],
      fn _event, _measurements, meta, _ -> send(me, {:body_write, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{user: user, vault: vault}
  end

  defp on! do
    read!(true)
    stop!(true)
  end

  defp read!(value), do: ServiceConfig.put_override(:body_from_state, value)
  defp stop!(value), do: ServiceConfig.put_override(:body_write_stop, value)

  defp write(user, vault, path, content) do
    {:ok, note} = Notes.upsert_note(user, vault, %{path: path, content: content}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
    CrdtRegistry.terminate_room(note.id)
    note
  end

  defp raw(user, id), do: Repo.with_tenant!(user.id, fn -> Engram.Fixtures.raw_note!(id) end)
  defp stamped?(user, id), do: BodyStamp.stamped?(raw(user, id).content_ciphertext)

  # The body row as Postgres holds it.
  defp row(id) do
    %{rows: [[ct_len, bytes]]} =
      Repo.query!(
        "SELECT octet_length(content_ct), content_bytes FROM note_bodies WHERE note_id = $1",
        [Ecto.UUID.dump!(id)]
      )

    %{ct_len: ct_len, bytes: bytes}
  end

  # What every server read serves.
  defp assert_reads(user, vault, id, path, text) do
    assert {:ok, %{content: ^text}} = Notes.get_note_by_id(user, vault, id)
    assert {:ok, %{content: ^text}} = Notes.get_note(user, vault, path)

    [{_, fetch}] = Notes.get_notes_within(user, vault, [path], 1_000_000)
    assert %{content: ^text} = fetch.()

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)
    assert %{content: ^text} = Enum.find(changes, &(&1.id == id))

    {:ok, worker} = Notes.fetch_note_for_worker(id, user.id)
    assert {:ok, %{content: ^text}} = Crypto.maybe_decrypt_note_fields(worker, user)
  end

  defp checkpoint!(user, vault, id, text) do
    {:ok, state} = Crypto.decrypt_crdt_state(raw(user, id), user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), text)
    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, id, doc)
  end

  describe "the switch" do
    test "off by default: the text is stored", %{user: u, vault: v} do
      read!(true)
      n = write(u, v, "a.md", @text)

      refute BodyWrite.on?()
      refute stamped?(u, n.id)
      refute_received {:body_write, _}
    end

    test "no effect unless body_from_state is on", %{user: u, vault: v} do
      stop!(true)

      for read <- [false, nil] do
        read!(read)
        refute BodyWrite.on?()
        n = write(u, v, "alone-#{inspect(read)}.md", @text)
        refute stamped?(u, n.id)
      end

      refute_received {:body_write, _}
    end

    test "both on: no text in content_ct, its size kept, every read right",
         %{user: u, vault: v} do
      both = write(u, v, "both.md", @text)
      on!()
      n = write(u, v, "once.md", @text)

      assert stamped?(u, n.id)
      assert row(n.id) == %{ct_len: BodyStamp.merged_bytes(), bytes: row(both.id).bytes}
      assert_received {:body_write, %{stored: :state, reason: :derived, kind: :text}}
      assert_reads(u, v, n.id, "once.md", @text)
    end
  end

  describe "every writer" do
    setup %{user: u, vault: v} do
      stored = write(u, v, "w.md", @text)
      refute stamped?(u, stored.id)
      on!()
      %{id: stored.id}
    end

    test "rewrite, twice at the same size", %{user: u, vault: v, id: id} do
      for text <- ["body one\n", "body two\n"] do
        write(u, v, "w.md", text)
        assert stamped?(u, id)
        # The body row and the notes row name the same write.
        assert NoteBody.drift_ids(Repo, [id]) == []
        assert_reads(u, v, id, "w.md", text)
      end
    end

    test "CRDT checkpoint", %{user: u, vault: v, id: id} do
      checkpoint!(u, v, id, "typed in the editor\n")
      assert stamped?(u, id)

      {:ok, %{content: text}} = Notes.get_note_by_id(u, v, id)
      assert text =~ "typed in the editor"
    end

    test "rename", %{user: u, vault: v, id: id} do
      {:ok, _} = Notes.rename_note(u, v, "w.md", "sub/renamed.md")
      assert stamped?(u, id)
      assert_reads(u, v, id, "sub/renamed.md", @text)
    end

    test "rename to a type that is not projected stores the text again",
         %{user: u, vault: v, id: id} do
      write(u, v, "w.md", "now stored once\n")
      assert stamped?(u, id)

      {:ok, _} = Notes.rename_note(u, v, "w.md", "w.txt")
      refute stamped?(u, id)
      assert_reads(u, v, id, "w.txt", "now stored once\n")
    end

    test "a save after its note was trashed", %{user: u, vault: v} do
      write(u, v, "w.md", "trashed text\n")
      :ok = Notes.delete_note(u, v, "w.md")
      # New text: the same text within a minute of the delete is refused as a
      # stale re-push (`:recently_deleted`).
      write(u, v, "w.md", "written after the delete\n")

      {:ok, live} = Notes.get_note(u, v, "w.md")
      assert live.content == "written after the delete\n"
      assert stamped?(u, live.id)
    end

    test "canvas", %{user: u, vault: v} do
      board =
        ~s({"nodes":[{"id":"a","type":"text","text":"Card","x":0,"y":0,"width":9,"height":9}],"edges":[]})

      n = write(u, v, "b.canvas", board)
      assert {:ok, :canvas, _} = BodyStamp.decode(raw(u, n.id).content_ciphertext)
      {:ok, %{content: text}} = Notes.get_note_by_id(u, v, n.id)
      assert Jason.decode!(text)["nodes"] |> hd() |> Map.get("text") == "Card"
    end
  end

  describe "what keeps content_ct" do
    setup do
      on!()
      :ok
    end

    test "a .txt note", %{user: u, vault: v} do
      n = write(u, v, "data.txt", "plain\n")
      refute stamped?(u, n.id)
      assert_received {:body_write, %{stored: :both, reason: :not_projectable}}
      assert_reads(u, v, n.id, "data.txt", "plain\n")
    end

    test "an empty note", %{user: u, vault: v} do
      n = write(u, v, "empty.md", "")
      refute stamped?(u, n.id)
      assert_received {:body_write, %{stored: :both, reason: :empty}}
    end

    test "no state, a state the derive refuses, or one that gives another text",
         %{user: u, vault: v} do
      n = write(u, v, "s.md", @text)
      row = raw(u, n.id)
      {:ok, enc} = Crypto.encrypt_note_fields(%{content: @text}, u, n.id)
      body = %{id: n.id, path: "s.md", text: @text}
      with_row = &Map.put(body, :row, &1)

      no_state = %{row | crdt_state_ciphertext: nil, crdt_state_nonce: nil}

      {:ok, {ct, nonce}} =
        Crypto.encrypt_crdt_state(<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>, u, n.id)

      refused = %{row | crdt_state_ciphertext: ct, crdt_state_nonce: nonce}
      flush()

      capture_log(fn ->
        assert BodyWrite.store(enc, u, body) == enc
        assert_received {:body_write, %{stored: :both, reason: :no_state}}
        assert BodyWrite.store(enc, u, with_row.(no_state)) == enc
        assert_received {:body_write, %{stored: :both, reason: :no_state}}
        assert BodyWrite.store(enc, u, with_row.(refused)) == enc
        assert_received {:body_write, %{stored: :both, reason: :derive_failed}}
      end)

      assert BodyWrite.store(enc, u, %{with_row.(row) | text: "other"}) == enc
      assert_received {:body_write, %{stored: :both, reason: :text_differs}}

      # The control: the same call with the row's own state drops the text.
      assert BodyStamp.stamped?(BodyWrite.store(enc, u, with_row.(row)).content_ciphertext)
    end
  end

  # `BodyDrift` `:canvas_blank_with_body`: the doc has no board, the stored
  # body is the only copy.
  describe "a canvas whose board is only in content_ct" do
    @board ~s({"nodes":[{"id":"a","type":"text","text":"Only here","x":0,"y":0,"width":9,"height":9}],"edges":[]})

    setup %{user: u, vault: v} do
      n = write(u, v, "only.canvas", @board)
      {:ok, state} = Yex.encode_state_as_update(CrdtBridge.new_doc())
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, u, n.id)
      Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
      %{id: n.id}
    end

    defp stored_board(u, id) do
      row = raw(u, id)
      refute BodyStamp.stamped?(row.content_ciphertext)
      {:ok, %{content: text}} = Crypto.decrypt_note_fields_stored(row, u)
      text
    end

    test "is read, renamed and checkpointed without losing it", %{user: u, vault: v, id: id} do
      stored = stored_board(u, id)
      assert stored =~ "Only here"
      on!()

      assert {:ok, %{content: ^stored}} = Crypto.maybe_decrypt_note_fields(raw(u, id), u)

      {:ok, _} = Notes.rename_note(u, v, "only.canvas", "moved.canvas")
      assert stored_board(u, id) == stored

      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, CrdtBridge.new_doc())
      assert stored_board(u, id) == stored
    end

    test "a blank doc never drops the text, even when it agrees", %{user: u, id: id} do
      on!()
      blank = Engram.Notes.BodyDrift.blank_canvas()
      {:ok, enc} = Crypto.encrypt_note_fields(%{content: blank}, u, id)
      flush()

      body = %{id: id, path: "only.canvas", text: blank, row: raw(u, id)}
      assert BodyWrite.store(enc, u, body) == enc
      assert_received {:body_write, %{stored: :both, reason: :blank_canvas}}
    end
  end

  # A stored body the state does not give back (an old release left it). A
  # rename edits no text: what only the stored body holds must stay there.
  test "a rename of a note whose stored body holds more keeps that body",
       %{user: u, vault: v} do
    n = write(u, v, "drift.md", @text)
    more = @text <> "only the stored body has this\n"
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: more}, u, n.id)

    Engram.Fixtures.write_note_body!(
      n.id,
      Map.take(enc, [:content_ciphertext, :content_nonce])
    )

    on!()
    {:ok, _} = Notes.rename_note(u, v, "drift.md", "drift2.md")

    refute stamped?(u, n.id)
    assert {:ok, %{content: ^more}} = Crypto.decrypt_note_fields_stored(raw(u, n.id), u)
  end

  describe "the copy a save makes of a drifted body (DriftedBody)" do
    setup %{user: u, vault: v} do
      on!()
      n = write(u, v, "keep.md", @text)
      assert stamped?(u, n.id)
      {:ok, key} = Crypto.dek_content_hash_key(u)
      %{note: raw(u, n.id), key: key}
    end

    test "has nothing to copy from a row with no stored text", %{user: u, note: note, key: key} do
      {:ok, state} = Crypto.decrypt_crdt_state(note, u)

      # Even when the hash no longer names what the state gives.
      other = %{note | path: "keep.md", content_hash: "another hash"}
      assert DriftedBody.check(other, state, u, key) == :clean
      assert DriftedBody.unjudged(note) == :clean
      assert DriftedBody.judge(note, u, key) == :equal
      # Its kind is in the stamp, so a row whose path is lost is judged too.
      nameless = %{
        note
        | path_ciphertext: nil,
          path_nonce: nil,
          folder_ref_id: nil,
          name_ciphertext: nil,
          name_nonce: nil
      }

      assert DriftedBody.judge(nameless, u, key) == :equal
    end

    test "still reports one whose state gives no text", %{user: u, note: note, key: key} do
      {:ok, {ct, nonce}} =
        Crypto.encrypt_crdt_state(<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>, u, note.id)

      bad = %{note | crdt_state_ciphertext: ct, crdt_state_nonce: nonce}
      capture_log(fn -> assert DriftedBody.judge(bad, u, key) == {:error, :unreadable} end)
    end

    test "a later save keeps no copy and loses no text", %{user: u, vault: v, note: note} do
      write(u, v, "keep.md", "a new text\n")
      checkpoint!(u, v, note.id, "typed after\n")
      {:ok, %{content: text}} = Notes.get_note_by_id(u, v, note.id)
      assert text =~ "typed after"

      revs = Repo.with_tenant!(u.id, fn -> Repo.all(Revision) end)
      refute Enum.any?(revs, &(&1.note_id == note.id and &1.origin == "drift"))
    end
  end

  describe "export and restore of a note with no stored text" do
    setup %{user: u, vault: v} do
      on!()
      n = write(u, v, "out.md", @text)
      assert stamped?(u, n.id)
      %{id: n.id}
    end

    for read <- [true, false] do
      test "the export holds its text (body_from_state #{read})", %{user: u, vault: v} do
        read!(unquote(read))
        contents = Contents.open(u.id, v.id)
        assert Contents.count(contents) == 1
        entries = contents |> Contents.entries() |> Enum.to_list()
        assert Contents.warning_count(contents) == 0
        Contents.close(contents)
        assert inspect(entries, limit: :infinity, printable_limit: :infinity) =~ "stored once"
      end
    end

    test "trash and restore give its text back", %{user: u, vault: v, id: id} do
      :ok = Notes.delete_note(u, v, "out.md")
      trashed = raw(u, id)
      assert trashed.deleted_at
      assert {:ok, %{content: @text}} = Crypto.decrypt_note_fields_stored(trashed, u)

      assert {:ok, _} = Engram.Folders.restore_item(u, v, :note, id)
      assert is_nil(raw(u, id).deleted_at)
      assert_reads(u, v, id, "out.md", @text)
    end
  end

  describe "turning the switches off again" do
    test "body_from_state off: rows saved without text still read right, the next save stores it",
         %{user: u, vault: v} do
      n = write(u, v, "back.md", "old text\n")
      on!()
      write(u, v, "back.md", @text)
      assert stamped?(u, n.id)

      read!(false)
      assert_reads(u, v, n.id, "back.md", @text)
      # Its code paths that name the stored body.
      assert {:ok, %{content: @text}} = Crypto.decrypt_note_fields_stored(raw(u, n.id), u)
      assert {:ok, %{content: @text}} = Crypto.decrypt_note_fields_unscrubbed(raw(u, n.id), u)

      write(u, v, "back.md", "after\n")
      refute stamped?(u, n.id)
      assert_reads(u, v, n.id, "back.md", "after\n")
    end

    test "a state that cannot be read is an error, never blank", %{user: u, vault: v} do
      on!()
      n = write(u, v, "lost.md", "SECRET body\n")
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>, u, n.id)
      Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)

      for read <- [true, false] do
        read!(read)

        log =
          capture_log(fn ->
            assert {:error, :decrypt_failed} = Crypto.maybe_decrypt_note_fields(raw(u, n.id), u)
          end)

        assert log =~ HMAC.hash_id(n.id)
        refute log =~ "SECRET"
        refute log =~ "lost.md"
      end
    end

    # A release from before the stamp opens `content_ct` as an envelope. It
    # must fail there: a NULL would read as a blank note.
    test "an older release gets an error for a stamp, not text", %{user: u, vault: v} do
      on!()
      n = write(u, v, "older.md", @text)
      %Note{content_ciphertext: ct, content_nonce: nonce} = raw(u, n.id)
      {:ok, dek} = Crypto.get_dek(u)

      assert is_binary(ct) and is_binary(nonce)
      assert byte_size(ct) < Envelope.tag_bytes()
      aad = Crypto.aad_for_row(:notes, :content, n.id)
      assert Envelope.decrypt(ct, nonce, dek, aad) == :error
    end
  end

  describe "page byte budgets" do
    for read <- [true, false] do
      test "a page of notes with no stored text is still cut (body_from_state #{read})",
           %{user: u, vault: v} do
        on!()

        ids =
          for i <- 1..5 do
            text = Base.encode64(:crypto.strong_rand_bytes(30 * 1024))
            write(u, v, "big#{i}.md", text).id
          end

        assert Enum.all?(ids, &stamped?(u, &1))
        read!(unquote(read))

        {:ok, %{changes: page, has_more: more}} =
          Notes.list_changes_by_seq(u, v, 0, limit: 500, max_bytes: 100 * 1024)

        assert more
        assert length(page) in 1..4
      end
    end
  end

  # The bytes a pass over many notes holds at once (`UserDekRotation`).
  test "loaded_length counts what is loaded: the state of a row with no text too",
       %{user: u, vault: v} do
    both = write(u, v, "both.md", @text)
    on!()
    once = write(u, v, "once.md", @text)

    size = fn id, fields ->
      Repo.with_tenant!(u.id, fn ->
        import Ecto.Query, only: [where: 3]

        Note
        |> where([n], n.id == ^id)
        |> NoteBody.select_map([:id], %{size: NoteBody.loaded_length(fields)})
        |> Repo.one!()
      end).size
    end

    for {id, always?} <- [{both.id, false}, {once.id, true}] do
      row = raw(u, id)
      content = byte_size(row.content_ciphertext)
      state = byte_size(row.crdt_state_ciphertext)
      assert size.(id, [:crdt_state_ciphertext]) == content + state
      assert size.(id, []) == if(always?, do: content + state, else: content)
    end
  end

  describe "version history" do
    test "a write over a note with no stored text records the replaced text",
         %{user: u, vault: v} do
      on!()
      n = write(u, v, "h.md", "first version\n")
      before = raw(u, n.id)
      assert BodyStamp.stamped?(before.content_ciphertext)

      assert :ok =
               Repo.with_tenant!(u.id, fn ->
                 Revisions.record_write(before, "sync", true, DateTime.utc_now())
               end)

      revs = Repo.with_tenant!(u.id, fn -> Repo.all(Revision) end)
      baseline = Enum.find(revs, &(&1.note_id == n.id and &1.origin == "baseline"))
      assert {:ok, "first version\n"} = Revisions.decrypt_pending(baseline, u)
      assert baseline.content_hash == before.content_hash
    end
  end

  test "a DEK rotation keeps the text readable", %{user: u, vault: v} do
    on!()
    n = write(u, v, "rot.md", @text)
    assert stamped?(u, n.id)

    assert :ok = UserDekRotation.rotate_user(u.id)
    u = Engram.Accounts.get_user_uncached(u.id)

    assert stamped?(u, n.id)
    assert {:ok, %{content: @text}} = Notes.get_note_by_id(u, v, n.id)
  end

  # The rotation retires the old key: skipped, the only copy of the text would
  # be lost for good. A stored text that does not open stops it as well.
  test "a DEK rotation stops at a note whose only copy does not open",
       %{user: u, vault: v} do
    on!()
    n = write(u, v, "stop.md", @text)
    {ct, nonce} = Envelope.encrypt("x", :crypto.strong_rand_bytes(32), "another key")
    Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)

    capture_log(fn ->
      assert_raise RuntimeError, ~r/column=crdt_state/, fn ->
        UserDekRotation.rotate_user(u.id)
      end
    end)

    assert raw(u, n.id).crdt_state_ciphertext == ct
  end

  # Written with compression off, so both of its envelopes are format 0.
  test "the envelope re-encode takes its state and leaves the stamp alone",
       %{user: u, vault: v} do
    on!()
    Application.put_env(:engram, :envelope_compression, false)
    on_exit(fn -> Application.put_env(:engram, :envelope_compression, true) end)
    n = write(u, v, "old-format.md", @text)
    before = raw(u, n.id)
    assert BodyStamp.stamped?(before.content_ciphertext)
    assert byte_size(before.crdt_state_nonce) == 12
    Application.put_env(:engram, :envelope_compression, true)

    log =
      capture_log(fn ->
        assert :ok = perform_job(Engram.Workers.ReencodeEnvelopes, %{user_id: u.id})
      end)

    refute log =~ "does not decrypt"
    refute Engram.Workers.ReencodeEnvelopes.legacy_rows?(u.id)
    assert byte_size(raw(u, n.id).crdt_state_nonce) == 13
    assert raw(u, n.id).content_ciphertext == before.content_ciphertext
    assert {:ok, %{content: @text}} = Notes.get_note_by_id(u, v, n.id)
  end

  test "content_envelope seals the derived text, or hands the stored one over",
       %{user: u, vault: v} do
    kept = raw(u, write(u, v, "kept.md", @text).id)
    pair = {kept.content_ciphertext, kept.content_nonce}
    assert Crypto.content_envelope(kept, u) == {:ok, pair}

    on!()
    once = raw(u, write(u, v, "sealed.md", @text).id)
    {:ok, {ct, nonce}} = Crypto.content_envelope(once, u)
    {:ok, dek} = Crypto.get_dek(u)
    aad = Crypto.aad_for_row(:notes, :content, once.id)
    assert Envelope.decrypt(ct, nonce, dek, aad) == {:ok, @text}
  end

  test "the shadow and the audit do not count it as a match", %{user: u, vault: v} do
    on!()
    n = write(u, v, "cmp.md", @text)

    assert BodyShadow.compare(u, n.id) == :state_only
    assert {:ok, result} = BodyDriftAudit.run(user_id: u.id, pause_ms: 0)
    assert %{state_only: 1, compared: 0, unexplained: 0} = result
  end

  test "the audit's count survives a stop, and a run stored before it goes on",
       %{user: u, vault: v} do
    on!()
    write(u, v, "a.md", @text)
    write(u, v, "b.md", @text)

    one = [user_id: u.id, pause_ms: 0, batch: 1]
    hop = [stop?: fn -> true end] ++ one
    {:stopped, held} = BodyDriftAudit.advance(BodyDriftAudit.new(), hop)
    assert held["state_only"] == 1
    assert BodyDriftAudit.complete?(held)
    assert {:walked, %{"state_only" => 2}} = BodyDriftAudit.advance(held, one)

    old =
      BodyDriftAudit.new()
      |> Map.delete("state_only")
      |> Map.update!("trashed", &Map.delete(&1, "state_only"))

    assert BodyDriftAudit.complete?(old)
    assert {:walked, %{"state_only" => 2}} = BodyDriftAudit.advance(old, one)
  end

  describe "the stamp" do
    test "round-trips, and the SQL size function agrees with it" do
      nonce = <<1>> <> :crypto.strong_rand_bytes(12)
      ct = :crypto.strong_rand_bytes(70_016)
      stamp = BodyStamp.new(:text, ct, nonce)

      assert BodyStamp.decode(stamp) == {:ok, :text, 70_000}
      assert BodyStamp.stored_bytes(stamp) == byte_size(ct)
      merged = Envelope.merge(nonce, stamp)
      assert byte_size(merged) == BodyStamp.merged_bytes()
      # Migration 20261230120000 names it as 26.
      assert BodyStamp.merged_bytes() == 26

      assert %{rows: [[70_000, 0, 1]]} =
               Repo.query!(
                 "SELECT note_body_payload_bytes($1), note_body_payload_bytes($2), note_body_payload_bytes($3)",
                 [merged, :binary.copy(<<1>>, 29), :binary.copy(<<1>>, 30)]
               )
    end

    test "every sealed body, the empty one included, is longer than a stamp", %{user: u} do
      stamp = BodyStamp.new(:text, <<0::128>>, :crypto.strong_rand_bytes(13))
      assert byte_size(stamp) < Envelope.tag_bytes()

      for text <- ["", "a", String.duplicate("a", 5_000)] do
        id = Ecto.UUID.generate()
        {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, u, id)

        assert byte_size(enc.content_ciphertext) >= Envelope.tag_bytes()
        refute BodyStamp.stamped?(enc.content_ciphertext)

        assert byte_size(Envelope.merge(enc.content_nonce, enc.content_ciphertext)) >
                 BodyStamp.merged_bytes()
      end
    end

    test "a real envelope or no body is never one" do
      for ct <- [nil, "", :crypto.strong_rand_bytes(16), <<1>>, <<9, 0::96>>],
          do: refute(BodyStamp.stamped?(ct))
    end
  end

  defp flush do
    receive do
      {:body_write, _} -> flush()
    after
      0 -> :ok
    end
  end
end
