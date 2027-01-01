defmodule Engram.Workers.BodyRepairRunTest do
  @moduledoc """
  The repair of listed notes whose stored text and CRDT text contradict
  (Engram#3395): only a listed note is touched, a person chose the side for
  exactly the row that was judged, both texts are in history first, and an
  edit always wins.

  async: false: the flags source and the pressure reading are node-wide.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Engram.{Crypto, Notes, Repo, ServiceConfig}
  alias Engram.Crypto.HMAC
  alias Engram.Maintenance.Cursor

  alias Engram.Notes.{
    BodyRepair,
    BodyStamp,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtPersistence,
    CrdtRegistry,
    Revision,
    Revisions
  }

  alias Engram.Test.FakePressure
  alias Engram.Workers.{BodyDriftAuditRun, BodyRepairRun}

  # `x😀😁y` with `😀` deleted by a device (Yjs 13), after y_ex 0.13.0 (yrs 0.25)
  # stored it. That release read it as `@stored`; the user kept `😁`.
  @cut Base.decode64!("AQMBAAQBB2NvbnRlbnQFePCfmICBAQEChAEDAXkBAQECAg==")
  @stored "x😀y"
  @cut_reads "x\u{FFFD}y"

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Repair", Ecto.UUID.generate())
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: level)
      FakePressure.reset()
      Application.delete_env(:engram, :checkpoint_interleave_hook)
    end)

    %{user: user, vault: vault}
  end

  defp make(user, vault, path, text) do
    {:ok, n} = Notes.upsert_note(user, vault, %{"path" => path, "content" => text}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
    CrdtRegistry.terminate_room(n.id)
    n.id
  end

  # A note as the old release left it: the cut state beside the text it read.
  defp cut!(user, vault, path \\ "Secret/cut.md") do
    id = make(user, vault, path, @stored)
    state!(user, id, @cut)
    id
  end

  defp state!(user, id, state) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, id)
    Engram.Fixtures.write_note_body!(id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
  end

  defp raw(user, id), do: Repo.with_tenant!(user.id, fn -> Engram.Fixtures.raw_note!(id) end)

  # {state's text, stored text}
  defp copies(user, id, path) do
    row = raw(user, id)
    {:ok, state} = Crypto.decrypt_crdt_state(row, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    {:ok, %{content: stored}} = Crypto.decrypt_note_fields_stored(row, user)
    {CrdtBridge.project(doc, path), stored}
  end

  defp flags(mode, list) do
    ServiceConfig.put_override(:body_repair, mode)
    ServiceConfig.put_override(:body_repair_notes, list)
  end

  defp run!(mode, list, opts \\ []) do
    :ok = Cursor.reset("body_repair")
    flags(mode, list)
    log = capture_log(fn -> assert :ok = BodyRepairRun.run(opts) end)
    assert log =~ "body repair done"
    log
  end

  # The outcome of the one listed note.
  defp outcome!(mode, entry), do: run!(mode, [entry]) |> field("outcome")

  # A field of the run's first note line.
  defp field(log, name) do
    line = log |> String.split("\n") |> Enum.find(&(&1 =~ "body repair note"))
    [_, value] = Regex.run(~r/\b#{name}=(\S+)/, line)
    value
  end

  defp seen!(id), do: run!("dry_run", [HMAC.hash_id(id)]) |> field("seen")
  defp entry!(id, side), do: "#{HMAC.hash_id(id)}:#{seen!(id)}:#{side}"

  defp history(user, id) do
    Repo.with_tenant!(user.id, fn ->
      # An open version holds no text yet.
      for r <- Repo.all(from(r in Revision, where: r.note_id == ^id, order_by: r.id)),
          {:ok, text} <- [Revisions.read_text(r, user)],
          do: {r.actor, text}
    end)
  end

  describe "the cause" do
    test "a state the old yrs stored reads with one U+FFFD; the text it stored has the emoji",
         %{user: u, vault: v} do
      id = cut!(u, v)
      assert copies(u, id, "a.md") == {@cut_reads, @stored}
    end

    test "the same device edit today leaves two, and both copies agree", %{user: u, vault: v} do
      # Yjs 13's own state after that edit.
      cut = Base.decode64!("AQMBAAQBB2NvbnRlbnQEeO+/vYEBAQKEAQME77+9eQEBAQIC")
      id = make(u, v, "a.md", "")
      {:ok, doc} = CrdtBridge.doc_from_state(cut)
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, doc)
      assert {"x\u{FFFD}\u{FFFD}y", "x\u{FFFD}\u{FFFD}y"} = copies(u, id, "a.md")
    end

    test "an edit after the damage stores the state's text: a difference left means no edit",
         %{user: u, vault: v} do
      for {path, edit} <- [
            {"room.md",
             fn id ->
               {:ok, doc} = CrdtBridge.doc_from_state(@cut)
               Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, "new ")
               :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, doc)
             end},
            {"rest.md",
             fn _id ->
               attrs = %{"path" => "rest.md", "content" => @stored <> " more"}
               {:ok, _} = Notes.upsert_note(u, v, attrs, actor: "api")
             end}
          ] do
        id = cut!(u, v, path)
        edit.(id)
        {derived, stored} = copies(u, id, path)
        assert derived == stored
        assert outcome!("dry_run", HMAC.hash_id(id)) == "same"
      end
    end
  end

  describe "dry_run" do
    test "writes nothing, and says what a person needs without a word of the note",
         %{user: u, vault: v} do
      id = cut!(u, v)
      before = {raw(u, id), history(u, id)}
      log = run!("dry_run", [HMAC.hash_id(id)])

      assert field(log, "outcome") == "would_repair"
      assert field(log, "replacement_only") == "true"
      assert field(log, "edited_after") == "no"
      assert field(log, "restorable") == "true"
      assert {raw(u, id), history(u, id)} == before
      for word <- ["Secret", "cut.md", @stored, "😀", id], do: refute(log =~ word)
    end

    test "a canvas: the fields that differ, counted; the user's own key is `other`",
         %{user: u, vault: v} do
      card = %{"id" => "n1", "type" => "text", "text" => "SECRET", "x" => 0, "y" => 0}
      board = &Engram.Json.encode!(%{"nodes" => [Map.merge(card, &1)], "edges" => []})
      old = board.(%{"x" => 5, "color" => "1", "myKey" => "PRIVATE"})
      id = make(u, v, "b.canvas", old)
      {:ok, doc} = CrdtBridge.doc_from_state(nil)
      :ok = CrdtBridge.ingest_for(doc, board.(%{"x" => 9}), "b.canvas")
      {:ok, state} = Yex.encode_state_as_update(doc)
      state!(u, id, state)

      log = run!("dry_run", [HMAC.hash_id(id)])
      assert log =~ ~r/fields="?color=1 other=1 x=1/
      assert field(log, "edited_after") == "unknown"
      for word <- ["SECRET", "myKey", "PRIVATE", "n1"], do: refute(log =~ word)

      assert outcome!("on", entry!(id, "stored")) == "repaired"
      {derived, stored} = copies(u, id, "b.canvas")
      assert derived == stored
      assert Engram.Json.decode(derived) == Engram.Json.decode(old)
    end

    test "counts fields, cards and edges" do
      a = ~s({"nodes":[{"id":"1","y":1,"zz":1},{"id":"2"}],"edges":[{"id":"e","toSide":"top"}]})
      b = ~s({"nodes":[{"id":"1","y":2,"zz":2},{"id":"3"}],"edges":[{"id":"e"}]})

      assert BodyRepair.fields(a, b) ==
               %{"y" => 1, "other" => 1, "toSide" => 1, "only_in_state" => 1, "only_in_body" => 1}
    end

    test "replacement_only?/2 is exact" do
      assert BodyRepair.replacement_only?("a\u{FFFD}b", "a😀b")
      refute BodyRepair.replacement_only?("a\u{FFFD}b", "a😀c")
      refute BodyRepair.replacement_only?("a\u{FFFD}b", "a😀😀b")
      refute BodyRepair.replacement_only?("a\u{FFFD}", "a")
      refute BodyRepair.replacement_only?("ab", "ab")
    end
  end

  describe "on" do
    for {side, text} <- [{"stored", @stored}, {"state", @cut_reads}] do
      test "#{side}: both copies become the chosen text, both texts are in history, and undo",
           %{user: u, vault: v} do
        text = unquote(text)
        other = if text == @stored, do: @cut_reads, else: @stored
        id = cut!(u, v)
        twin = cut!(u, v, "twin.md")
        twin_row = raw(u, twin)
        entry = entry!(id, unquote(side))
        EngramWeb.Endpoint.subscribe("sync:#{u.id}:#{v.id}")

        assert outcome!("on", entry) == "repaired"
        assert copies(u, id, "a.md") == {text, text}
        assert {:ok, %{content: ^text}} = Notes.get_note_by_id(u, v, id)
        assert_receive %Phoenix.Socket.Broadcast{event: "note_changed"}
        kept = history(u, id)
        assert {"maintenance", other} in kept
        assert {"body_repair_result", text} in kept
        # Not listed: not touched.
        assert raw(u, twin) == twin_row

        assert outcome!("undo", HMAC.hash_id(id)) == "undone"
        assert copies(u, id, "a.md") == {other, other}
        assert raw(u, twin) == twin_row
        assert outcome!("undo", HMAC.hash_id(id)) == "same"
      end
    end

    test "a device that made the cut, and a new one, get the repaired text", %{user: u, vault: v} do
      id = cut!(u, v)
      assert outcome!("on", entry!(id, "stored")) == "repaired"
      {:ok, state} = Crypto.decrypt_crdt_state(raw(u, id), u)
      device = Base.decode64!("AQMBAAQBB2NvbnRlbnQEeO+/vYEBAQKEAQME77+9eQEBAQIC")

      for own <- [nil, device] do
        {:ok, doc} = CrdtBridge.doc_from_state(own)
        :ok = Yex.apply_update(doc, state)
        assert CrdtBridge.project(doc, "a.md") == @stored
      end
    end

    test "with reads and writes of the stored text off, as after the write stop",
         %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      for key <- [:body_from_state, :body_write_stop], do: ServiceConfig.put_override(key, true)
      assert outcome!("on", entry) == "repaired"
      assert BodyStamp.stamped?(raw(u, id).content_ciphertext)
      assert {:ok, %{content: @stored}} = Notes.get_note_by_id(u, v, id)
    end

    test "without a side nothing is written", %{user: u, vault: v} do
      id = cut!(u, v)
      before = raw(u, id)
      assert outcome!("on", HMAC.hash_id(id)) == "not_judged"
      assert raw(u, id) == before
    end

    test "a note whose row moved since the dry run is left alone", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      # Any write takes a fresh nonce: here the same state again.
      state!(u, id, @cut)
      before = raw(u, id)
      assert outcome!("on", entry) == "changed_since"
      assert raw(u, id) == before
      assert history(u, id) == []
    end

    test "an edit between the read and the write wins", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :before_expected_lock ->
          Application.delete_env(:engram, :checkpoint_interleave_hook)
          attrs = %{"path" => "Secret/cut.md", "content" => "the user's\n"}
          {:ok, _} = Notes.upsert_note(u, v, attrs, actor: "api")

        _ ->
          :ok
      end)

      assert outcome!("on", entry) == "changed_since"
      assert copies(u, id, "a.md") == {"the user's\n", "the user's\n"}
    end

    test "an edit waiting in the update log: left alone", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      Engram.Fixtures.opaque_tail_row!(u.id, v.id, id)
      before = raw(u, id)
      assert outcome!("on", entry) == "edit_waiting"
      assert raw(u, id) == before
    end

    test "a stored body that is not the last saved text is left alone", %{user: u, vault: v} do
      id = cut!(u, v)
      {:ok, enc} = Crypto.encrypt_note_fields(%{content: "older"}, u, id)
      body = Map.take(enc, [:content_ciphertext, :content_nonce])
      Engram.Fixtures.write_note_body!(id, body)
      assert outcome!("on", entry!(id, "stored")) == "hash_not_stored"
      assert copies(u, id, "a.md") == {@cut_reads, "older"}
    end

    test "no copy in history, no repair", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      before = raw(u, id)
      # The pair's second row fails; the first alone is no pair.
      Repo.query!("""
      ALTER TABLE note_revisions ADD CONSTRAINT no_repair_copy
      CHECK (actor NOT IN ('body_repair', 'body_repair_result')) NOT VALID
      """)

      assert outcome!("on", entry) == "copy_failed"
      assert raw(u, id) == before
    end

    test "a board a save cannot hold whole is left alone", %{user: u, vault: v} do
      id = make(u, v, "b.canvas", ~s({"nodes":[{"id":"1","x":1}],"edges":[]}))
      twice = ~s({"nodes":[{"id":"1","x":2},{"id":"1","x":3}],"edges":[]})
      {:ok, enc} = Crypto.encrypt_note_fields(%{content: twice}, u, id)
      Engram.Fixtures.write_note_body!(id, Map.take(enc, [:content_ciphertext, :content_nonce]))
      {:ok, key} = Crypto.dek_content_hash_key(u)
      hash = Crypto.hmac_content_hash(key, twice)

      Repo.with_tenant!(u.id, fn ->
        Repo.update_all(from(n in Engram.Notes.Note, where: n.id == ^id),
          set: [content_hash: hash]
        )
      end)

      before = raw(u, id)
      assert outcome!("on", entry!(id, "stored")) == "not_restorable"
      assert raw(u, id) == before
    end

    test "an edit that reaches the log while the repair is written is kept, and counted",
         %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :after_note_read -> Engram.Fixtures.opaque_tail_row!(u.id, v.id, id)
        _ -> :ok
      end)

      assert outcome!("on", entry) == "not_confirmed"
      assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM crdt_update_log")
    end

    test "while the user's key is being rotated nothing is written", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")

      Repo.query!("UPDATE users SET dek_rotation_locked_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(u.id)
      ])

      Engram.Accounts.evict_user(u.id)
      before = raw(u, id)
      assert outcome!("on", entry) == "rotation_locked"
      assert raw(u, id) == before
    end

    test "a note in a trashed vault is left alone", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      {:ok, _} = Engram.Vaults.delete_vault(u, v.id)
      before = raw(u, id)
      assert outcome!("on", entry) == "trashed"
      assert raw(u, id) == before
    end

    test "a trashed note is left alone", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      :ok = Notes.delete_note(u, v, "Secret/cut.md")
      before = raw(u, id)
      assert outcome!("on", entry) == "trashed"
      assert raw(u, id) == before
    end

    test "a run that died after the copies uses them again", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :before_expected_lock -> raise "killed"
        _ -> :ok
      end)

      assert outcome!("on", entry) == "failed"
      Application.delete_env(:engram, :checkpoint_interleave_hook)
      kept = history(u, id)
      assert length(kept) == 2
      assert outcome!("on", entry) == "repaired"
      assert Enum.count(history(u, id), fn {actor, _} -> actor == "body_repair_result" end) == 1
    end
  end

  describe "the review's probes" do
    # A state whose body is `text`, CRs included, beside that stored text.
    defp two!(user, vault, path, state, stored) do
      id = make(user, vault, path, "")
      {:ok, doc} = CrdtBridge.doc_from_state(nil)
      Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, state)
      {:ok, update} = Yex.encode_state_as_update(doc)
      state!(user, id, update)
      {:ok, enc} = Crypto.encrypt_note_fields(%{content: stored}, user, id)
      Engram.Fixtures.write_note_body!(id, Map.take(enc, [:content_ciphertext, :content_nonce]))
      {:ok, key} = Crypto.dek_content_hash_key(user)
      hash = Crypto.hmac_content_hash(key, stored)

      Repo.with_tenant!(user.id, fn ->
        Repo.update_all(from(n in Engram.Notes.Note, where: n.id == ^id),
          set: [content_hash: hash]
        )
      end)

      id
    end

    # A device's edit that only the update log holds.
    # The note's state with its whole log, as a reader has it.
    defp whole_doc!(user, vault, id) do
      {:ok, state} = Crypto.decrypt_crdt_state(raw(user, id), user)
      rows = Repo.with_tenant!(user.id, fn -> CrdtPersistence.tail_rows(id, vault.id) end)
      {:ok, doc} = CrdtPersistence.strict_doc(state, user, id, rows)
      doc
    end

    # Another save of the row, as far as `expected_note:` can tell.
    defp bump!(user, id) do
      Repo.with_tenant!(user.id, fn ->
        Repo.query!("UPDATE notes SET seq = seq + 1 WHERE id = $1", [Ecto.UUID.dump!(id)])
      end)
    end

    defp log!(user, vault, id, edit) do
      {:ok, state} = Crypto.decrypt_crdt_state(raw(user, id), user)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      {:ok, vector} = Yex.encode_state_vector(doc)
      edit.(Yex.Doc.get_text(doc, CrdtBridge.text_name()))
      {:ok, update} = Yex.encode_state_as_update(doc, vector)
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, id)
      row = Engram.Fixtures.opaque_tail_row!(user.id, vault.id, id)

      Repo.update_all(
        from(t in Engram.Notes.CrdtUpdateLog, where: t.id == ^row.id),
        [set: [update_ciphertext: ct, update_nonce: nonce]],
        skip_tenant_check: true
      )
    end

    defp die_before_write!(entry) do
      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :before_expected_lock -> raise "killed"
        _ -> :ok
      end)

      assert outcome!("on", entry) == "failed"
      Application.delete_env(:engram, :checkpoint_interleave_hook)
    end

    for side <- ["stored", "state"] do
      test "undo of a #{side} repair that wrote nothing writes nothing", %{user: u, vault: v} do
        id = cut!(u, v)
        die_before_write!(entry!(id, unquote(side)))
        before = raw(u, id)
        assert outcome!("undo", HMAC.hash_id(id)) == "copy_missing"
        assert raw(u, id) == before

        # Nor after a checkpoint made the copies one: no repair did that.
        {:ok, doc} = CrdtBridge.doc_from_state(@cut)
        :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, doc)
        before = raw(u, id)
        assert outcome!("undo", HMAC.hash_id(id)) == "copy_missing"
        assert raw(u, id) == before
      end

      test "a CRLF note, side #{side}: repaired in LF, and undone", %{user: u, vault: v} do
        cut = "x\u{FFFD}y\r\nb\u{FFFD}c"
        id = two!(u, v, "crlf.md", cut, "x😀y\r\nb😀c")
        log = run!("dry_run", [HMAC.hash_id(id)])
        assert field(log, "replacement_only") == "true"

        {won, lost} =
          if unquote(side) == "stored",
            do: {"x😀y\nb😀c", "x\u{FFFD}y\nb\u{FFFD}c"},
            else: {"x\u{FFFD}y\nb\u{FFFD}c", "x😀y\nb😀c"}

        assert outcome!("on", entry!(id, unquote(side))) == "repaired"
        assert {:ok, %{content: read}} = Notes.get_note_by_id(u, v, id)
        assert String.replace(read, "\r", "") == won
        assert outcome!("undo", HMAC.hash_id(id)) == "undone"
        assert {:ok, %{content: read}} = Notes.get_note_by_id(u, v, id)
        assert String.replace(read, "\r", "") == lost
      end

      for reads <- [true, false] do
        test "side #{side}, body_from_state #{reads}: links and index follow, as does undo",
             %{user: u, vault: v} do
          ServiceConfig.put_override(:body_from_state, unquote(reads))
          id = cut!(u, v)
          entry = entry!(id, unquote(side))

          {won, lost} =
            if unquote(side) == "stored", do: {@stored, @cut_reads}, else: {@cut_reads, @stored}

          for {mode, listed, outcome, text} <- [
                {"on", entry, "repaired", won},
                {"undo", HMAC.hash_id(id), "undone", lost}
              ] do
            # Indexed under the hash the write will leave: the embed would skip it.
            {:ok, key} = Crypto.dek_content_hash_key(u)
            hash = Crypto.hmac_content_hash(key, text)
            row = from(n in Engram.Notes.Note, where: n.id == ^id)

            Repo.with_tenant!(u.id, fn ->
              {1, _} = Engram.Notes.IndexState.update_all(row, set: [embed_hash: hash])
            end)

            Repo.query!("DELETE FROM oban_jobs")
            assert outcome!(mode, listed) == outcome

            assert [_one] =
                     all_enqueued(worker: Engram.Workers.NoteCommitted, args: %{note_id: id})

            assert %{content_hash: ^hash, embed_hash: nil} =
                     Repo.with_tenant!(u.id, fn -> Repo.one(row) end)
          end
        end
      end
    end

    test "a note open on a device is repaired, and undone before its next checkpoint",
         %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      {:ok, _} = CrdtRegistry.ensure_started(u.id, v.id, id)
      assert outcome!("on", entry) == "repaired"
      assert %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM crdt_update_log")
      assert n > 0
      assert outcome!("undo", HMAC.hash_id(id)) == "undone"
      CrdtRegistry.terminate_room(id)
      assert {:ok, %{content: @cut_reads}} = Notes.get_note_by_id(u, v, id)
    end

    test "undo leaves a note whose log holds an edit, readable or not", %{user: u, vault: v} do
      id = cut!(u, v)
      assert outcome!("on", entry!(id, "stored")) == "repaired"
      before = raw(u, id)
      Engram.Fixtures.opaque_tail_row!(u.id, v.id, id)
      assert outcome!("undo", HMAC.hash_id(id)) == "changed_since"
      Repo.query!("DELETE FROM crdt_update_log")

      log!(u, v, id, &Yex.Text.insert(&1, 0, "typed "))

      assert outcome!("undo", HMAC.hash_id(id)) == "changed_since"
      assert raw(u, id) == before
    end

    test "undo continues a log that wrote the same text again", %{user: u, vault: v} do
      id = cut!(u, v)
      assert outcome!("on", entry!(id, "stored")) == "repaired"

      log!(u, v, id, fn text ->
        length = Yex.Text.length(text)
        Yex.Text.delete(text, 0, length)
        Yex.Text.insert(text, 0, @stored)
      end)

      assert outcome!("undo", HMAC.hash_id(id)) == "undone"
      CrdtRegistry.terminate_room(id)
      assert {:ok, %{content: @cut_reads}} = Notes.get_note_by_id(u, v, id)
    end

    test "a log that cannot be read is not an empty note", %{user: u, vault: v} do
      id = two!(u, v, "empty.md", "x\u{FFFD}y", "")
      assert outcome!("on", entry!(id, "state")) == "repaired"
      Engram.Fixtures.opaque_tail_row!(u.id, v.id, id)
      assert outcome!("undo", HMAC.hash_id(id)) == "changed_since"
    end

    test "the walk keeps its place between hops and over a killed one", %{user: u, vault: v} do
      ids = for n <- 1..3, do: cut!(u, v, "#{n}.md")
      flags("on", Enum.map(ids, &entry!(&1, "stored")))
      :ok = Cursor.reset("body_repair")
      one = [hop_ms: -1, pause_ms: 0]

      log =
        capture_log(fn ->
          assert {:snooze, _} = BodyRepairRun.run(one)
          assert %{"state" => "running", "snapshot" => %{"met" => 1}} = Cursor.get("body_repair")
          first = Cursor.get("body_repair")
          assert {:snooze, _} = BodyRepairRun.run(one)
          # Killed before it stored its place.
          :ok = Cursor.put("body_repair", first)
          assert :ok = BodyRepairRun.run()
        end)

      assert log =~ ~r/body repair done.*outcomes="?repaired=2 same=1/ or
               log =~ ~r/outcomes="?repaired=2 same=1/

      assert Enum.all?(ids, &(copies(u, &1, "a.md") == {@stored, @stored}))
      assert capture_log(fn -> assert :ok = BodyRepairRun.run() end) == ""
    end

    test "an open note that saves itself while it is undone is still undone", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      {:ok, _} = CrdtRegistry.ensure_started(u.id, v.id, id)
      assert outcome!("on", entry) == "repaired"
      before = raw(u, id).crdt_state_nonce

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :before_expected_lock ->
          Application.delete_env(:engram, :checkpoint_interleave_hook)
          :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, whole_doc!(u, v, id))
          assert raw(u, id).crdt_state_nonce != before

        _ ->
          :ok
      end)

      assert outcome!("undo", HMAC.hash_id(id)) == "undone"
      refute Application.get_env(:engram, :checkpoint_interleave_hook)
    end

    test "an undo stops at a note that keeps moving", %{user: u, vault: v} do
      id = cut!(u, v)
      assert outcome!("on", entry!(id, "stored")) == "repaired"

      tries = :counters.new(1, [])

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :before_expected_lock ->
          :counters.add(tries, 1, 1)
          bump!(u, id)

        _ ->
          :ok
      end)

      assert outcome!("undo", HMAC.hash_id(id)) == "changed_since"
      assert :counters.get(tries, 1) == 3
    end

    test "typing that arrives while an undo runs is kept", %{user: u, vault: v} do
      id = cut!(u, v)
      entry = entry!(id, "stored")
      {:ok, _} = CrdtRegistry.ensure_started(u.id, v.id, id)
      assert outcome!("on", entry) == "repaired"

      # The undo's next read after the note is its pair, in note_revisions.
      Process.put(:typed, false)

      type = fn _, _, meta, _ ->
        if meta.source == "note_revisions" and Process.get(:typed) == false do
          Process.put(:typed, true)
          log!(u, v, id, &Yex.Text.insert(&1, 0, "typed "))
        end
      end

      :telemetry.attach("typing-during-undo", [:engram, :repo, :query], type, nil)
      on_exit(fn -> :telemetry.detach("typing-during-undo") end)

      # `changed_since` when the room saves itself during the undo: the retry
      # then reads the typed text.
      assert outcome!("undo", HMAC.hash_id(id)) in ["not_confirmed", "changed_since"]
      assert Process.get(:typed)
      CrdtRegistry.terminate_room(id)
      assert CrdtBridge.project(whole_doc!(u, v, id), "a.md") =~ "typed "
    end
  end

  describe "undo" do
    test "an edit after the repair wins", %{user: u, vault: v} do
      id = cut!(u, v)
      assert outcome!("on", entry!(id, "stored")) == "repaired"
      attrs = %{"path" => "Secret/cut.md", "content" => "later\n"}
      {:ok, _} = Notes.upsert_note(u, v, attrs, actor: "api")
      assert outcome!("undo", HMAC.hash_id(id)) == "changed_since"
      assert copies(u, id, "a.md") == {"later\n", "later\n"}
    end

    test "a note never repaired has nothing to undo", %{user: u, vault: v} do
      id = cut!(u, v)
      assert outcome!("undo", HMAC.hash_id(id)) == "copy_missing"
      assert copies(u, id, "a.md") == {@cut_reads, @stored}
    end
  end

  describe "the run" do
    test "off by default: nothing queued, nothing read", %{user: u, vault: v} do
      cut!(u, v)
      assert :ok = BodyRepairRun.wake()
      refute_enqueued(worker: BodyRepairRun)
      assert capture_log(fn -> assert :ok = BodyRepairRun.run() end) == ""
    end

    test "the audit's tick queues it, once per order", %{user: u, vault: v} do
      id = cut!(u, v)
      flags("dry_run", [HMAC.hash_id(id)])

      capture_log(fn ->
        assert :ok = perform_job(BodyDriftAuditRun, %{})
        assert_enqueued(worker: BodyRepairRun)
        assert :ok = BodyRepairRun.run()
      end)

      assert capture_log(fn -> assert :ok = BodyRepairRun.run() end) == ""
      assert %{"mode" => "dry_run"} = Cursor.get("body_repair")
      flags("off", [])
      assert :ok = BodyRepairRun.run()
      assert Cursor.get("body_repair") == nil
    end

    test "finds its notes over many pages, and names one that is not there",
         %{user: u, vault: v} do
      ids = for n <- 1..3, do: cut!(u, v, "#{n}.md")
      gone = HMAC.hash_id(Ecto.UUID.generate())
      log = run!("dry_run", [gone | Enum.map(ids, &HMAC.hash_id/1)], batch: 1)
      assert log =~ ~r/outcomes="?not_found=1 would_repair=3/
    end

    test "the flag turned off stops before the next note", %{user: u, vault: v} do
      ids = for n <- 1..2, do: cut!(u, v, "#{n}.md")
      entries = Enum.map(ids, &entry!(&1, "stored"))
      flags("on", entries)

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :before_expected_lock -> ServiceConfig.put_override(:body_repair, "off")
        _ -> :ok
      end)

      log = capture_log(fn -> assert {:snooze, _} = BodyRepairRun.run() end)
      assert log =~ "body repair progress"
      assert :ok = BodyRepairRun.run()
      assert Cursor.get("body_repair") == nil
      assert Enum.count(ids, &(copies(u, &1, "a.md") == {@stored, @stored})) == 1
    end
  end

  test "parse/1 takes only whole entries, each note once" do
    h = String.duplicate("a", 64)
    s = String.duplicate("b", 16)
    assert {:ok, [%{hmac: ^h, seen: nil, side: nil}]} = BodyRepair.parse([h])
    assert {:ok, [%{seen: ^s, side: :state}]} = BodyRepair.parse(["#{h}:#{s}:state"])

    for bad <- [nil, h, [1], [h <> "\n"], ["#{h}:stored"], ["#{h}:#{s}"], [h, "#{h}:#{s}:stored"]],
        do: assert(BodyRepair.parse(bad) == :error)

    assert BodyRepair.parse(for n <- 100..200, do: String.pad_leading("#{n}", 64, "0")) == :error
  end
end
