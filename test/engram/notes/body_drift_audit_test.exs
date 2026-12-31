defmodule Engram.Notes.BodyDriftAuditTest do
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Notes
  alias Engram.Notes.{BodyDriftAudit, BodyShadow, CanvasCodec, CrdtBridge, CrdtCheckpoint}
  alias Engram.Notes.{CrdtRegistry, CrdtUpdateLog, HardDelete, Note}
  alias Engram.Test.FakePressure

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "BodyDrift", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp note(user, vault, path, content) do
    {:ok, note} = Notes.upsert_note(user, vault, %{path: path, content: content}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
    CrdtRegistry.terminate_room(note.id)
    note
  end

  # Re-seal a different body into the note's content_ct, behind the writers'
  # back: the state and the stored text now disagree.
  defp drift!(user, note_id, text) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, user, note_id)

    Engram.Fixtures.write_note_body!(note_id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )
  end

  test "stored bodies match the text derived from their state", %{user: user, vault: vault} do
    note(user, vault, "A/Plain.md", "# Plain\n\nbody\n")
    note(user, vault, "A/Front.md", "---\ntitle: Hi\ntags: [a, b]\n---\nÜnïcödé 日本語 👩‍👩‍👧\n")
    note(user, vault, "A/data.txt", "not projectable\n")

    assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)

    assert %{
             scanned: 3,
             compared: 2,
             matched: 2,
             mismatched: 0,
             unexplained: 0,
             null_state_with_content: 0,
             errors: errors,
             kinds: %{text: %{notes: 2}, other: %{notes: 1}},
             decode: %{"<4KB" => %{notes: 2}}
           } = result

    assert errors == %{}
  end

  test "a drifted body is unexplained: counted, its id only as an HMAC, no text logged",
       %{user: user, vault: vault} do
    n = note(user, vault, "B/Drift.md", "the real body\n")
    note(user, vault, "B/Fine.md", "fine\n")
    drift!(user, n.id, "SECRET drifted body\n")

    log =
      capture_log(fn ->
        assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)
        assert %{compared: 2, matched: 1, mismatched: 1, unexplained: 1} = result
        assert result.classes == %{unexplained: 1}
        assert result.mismatches == %{{:text, "<4KB"} => 1}
        assert result.mismatch_ids == [HMAC.hash_id(n.id)]
      end)

    refute log =~ n.id
    refute log =~ "SECRET"
    refute log =~ "real body"
    refute log =~ "Drift.md"
  end

  # The staging shapes (12-16): each is a mismatch with a known cause, so
  # the gate metric `unexplained` stays 0 and no id is logged.
  test "root-caused shapes are classified, not unexplained", %{user: user, vault: vault} do
    dup = note(user, vault, "G/Dup.md", "---\ntitle: Hi\nreviewed: true\n---\nbody\n")
    drift!(user, dup.id, "---\ntitle: Hi\nreviewed: true\ntitle: Hi\nreviewed: true\n---\nbody\n")
    flow = note(user, vault, "G/Flow.md", "---\ntags:\n  - a\n  - b\n---\nbody\n")
    drift!(user, flow.id, "---\ntags: [a, b]\n---\nbody\n")
    board = note(user, vault, "G/Board.canvas", ~s({"nodes":[],"edges":[]}))
    drift!(user, board.id, "{}")

    log =
      capture_log(fn ->
        assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)
        assert %{mismatched: mismatched, unexplained: 0, mismatch_ids: []} = result

        # The canvas write may store the blank board byte for byte (a match).
        assert result.classes[:frontmatter_format_only] == 2
        assert mismatched == 2 + Map.get(result.classes, :canvas_blank, 0)
      end)

    refute log =~ "body drift audit mismatch"
  end

  # Cards only the stored body holds are the boards a write can drop. The log
  # says so per note in fixed names and counts.
  test "each drifted canvas says why, and the boards at risk are counted apart",
       %{user: user, vault: vault} do
    card = &~s({"id":"SECRET#{&1}","type":"text","text":"SECRET"})
    board = &~s({"nodes":[#{Enum.map_join(&1, ",", card)}],"edges":[]})
    keys = ~s({"SECRETkey":1,"nodes":[],"edges":[]})

    for {name, state, body} <- [
          {"keys", keys, board.([1, 2])},
          {"blank", ~s({"nodes":[],"edges":[]}), board.([1])},
          {"some", board.([1]), board.([1, 2])},
          {"unwritten", board.([1]), ""},
          {"format", board.([1]), board.([1])}
        ] do
      n = note(user, vault, "R/#{name}.canvas", state)
      drift!(user, n.id, body)
    end

    log =
      capture_log(fn ->
        assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)
        assert %{unexplained: 2, canvas_blank_with_body: 1} = result
        assert %{canvas_format_only: 1, canvas_never_stored: 1} = result.classes
        assert %{canvas_board_only_in_body: 2, canvas_cards_only_in_body: 1} = result
        assert %{canvas_board_beside_keys: 1, canvas_shown_empty: 2, at_risk: 3} = result
        assert %{canvas_board_only_in_body: 0, at_risk: 0} = result.trashed

        assert result.reasons == %{
                 "canvas.board_only_in_body.since_2026_12" => 1,
                 "canvas.cards_only_in_body.since_2026_12" => 1
               }
      end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "keys_only=true"))

    for field <- ~w(drift_reason=board_only_in_body only_in_body=2 only_in_state=0 nodes_state=0
                    nodes_body=2 edges_body=0 device_empty=true),
        do: assert(line =~ field)

    refute log =~ "SECRET"
  end

  # An empty stored body is explained only if no save can have put it there.
  @one_card ~s({"nodes":[{"id":"a","type":"text","text":"x"}],"edges":[]})

  for {name, body} <- [empty: "", blank: " \n"] do
    test "an accepted #{name} save over a board is not 'never stored'",
         %{user: user, vault: vault} do
      note(user, vault, "P/a.canvas", @one_card)
      n = note(user, vault, "P/a.canvas", unquote(body))

      capture_log(fn ->
        assert {:ok, %{unexplained: 1}} = BodyDriftAudit.run(user_id: user.id)
        assert BodyShadow.compare(user, n.id) == :unexplained
      end)
    end
  end

  test "a plugin board no save ever stored is explained", %{user: user, vault: vault} do
    n = note(user, vault, "P/b.canvas", "")
    doc = CrdtBridge.new_doc()
    :ok = CanvasCodec.seed_into(doc, @one_card)
    put_state!(user, n.id, doc)

    assert {:ok, %{unexplained: 0, canvas_shown_empty: 0, classes: %{canvas_never_stored: 1}}} =
             BodyDriftAudit.run(user_id: user.id)

    assert BodyShadow.compare(user, n.id) == :canvas_never_stored
  end

  test "a board held only as old text is counted and logged as shown empty",
       %{user: user, vault: vault} do
    n = note(user, vault, "P/c.canvas", "")
    doc = CrdtBridge.new_doc()
    Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, @one_card)
    put_state!(user, n.id, doc)

    log =
      capture_log(fn ->
        assert {:ok, %{canvas_shown_empty: 1}} = BodyDriftAudit.run(user_id: user.id)
      end)

    assert log =~ "body drift audit canvas shown empty"
    assert log =~ HMAC.hash_id(n.id)
  end

  defp put_state!(user, note_id, doc) do
    {:ok, state} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, note_id)
    Engram.Fixtures.write_note_body!(note_id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
  end

  # What tells a cause apart (Engram#3395): which characters differ, and whose
  # text the row's content hash is, so which copy the last save wrote.
  test "an unexplained note says what kind of characters differ and which copy the hash is of",
       %{user: user, vault: vault} do
    {:ok, key} = Crypto.dek_content_hash_key(user)

    lines =
      for {name, of} <- [state: "a SECRET\n", body: "a\u00A0SECRET\n", neither: "gone\n"] do
        n = note(user, vault, "H/#{name}.md", "a SECRET\n")
        drift!(user, n.id, "a\u00A0SECRET\n")

        {1, _} =
          Engram.Repo.update_all(
            from(n in Note, where: n.id == ^n.id),
            [set: [content_hash: Crypto.hmac_content_hash(key, of)]],
            skip_tenant_check: true
          )

        {name, HMAC.hash_id(n.id)}
      end

    log = capture_log(fn -> assert {:ok, _} = BodyDriftAudit.run(user_id: user.id) end)

    for {name, hmac} <- lines do
      assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ hmac))
      assert line =~ "hash_of=#{name}"
      assert line =~ "changed_state=lines=1 space=1"
      assert line =~ "changed_body=lines=1 nbsp=1"
    end

    refute log =~ "SECRET"
    refute log =~ Crypto.hmac_content_hash(key, "a SECRET\n")
  end

  # Prod notes store no path: `.canvas` is known only from the derived one.
  test "a note with no stored path is compared by its derived path",
       %{user: user, vault: vault} do
    :ok = Engram.KeylessNotes.install_shape!()
    board = ~s({"nodes":[{"id":"n1","type":"text"}],"edges":[]})

    for {path, state, body} <- [
          {"K/same.canvas", board, board},
          {"K/keys.canvas", ~s({"k":1,"nodes":[],"edges":[]}), board},
          {"K/a.md", "a\n", "b\n"}
        ] do
      n = note(user, vault, path, state)
      drift!(user, n.id, body)
      :ok = Engram.KeylessNotes.keyless!(n.id)
      assert %Note{path_ciphertext: nil, path_hmac: nil} = Engram.Fixtures.raw_note!(n.id)
    end

    capture_log(fn ->
      assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)
      assert %{canvas_board_beside_keys: 1, not_projectable: 0, errors: errors} = result
      assert errors == %{}

      assert result.reasons == %{
               "canvas.board_only_in_body.since_2026_12" => 1,
               "text.text_on_both_sides.since_2026_12" => 1
             }
    end)
  end

  # 400 alike canvases once filled the log and hid the rest.
  test "every unexplained note is counted by reason and age; the log keeps room for the rare",
       %{user: user, vault: vault} do
    board = ~s({"nodes":[{"id":"n1","type":"text"}],"edges":[]})

    old =
      for i <- 1..22 do
        n = note(user, vault, "Q/#{i}.canvas", board)
        drift!(user, n.id, ~s({"nodes":[],"edges":[]}))
        n.id
      end

    {22, _} =
      Engram.Repo.update_all(
        from(n in Note, where: n.id in ^old),
        [set: [created_at: ~U[2026-11-30 23:59:59.000000Z]]],
        skip_tenant_check: true
      )

    rare = note(user, vault, "Q/rare.canvas", ~s({"nodes":[],"edges":[]}))
    drift!(user, rare.id, board)
    keys = note(user, vault, "Q/keys.canvas", ~s({"k":1,"nodes":[],"edges":[]}))
    drift!(user, keys.id, board)

    texts =
      for i <- 1..21 do
        n = note(user, vault, "Q/#{i}.md", "a\n")
        drift!(user, n.id, "b\n")
        n
      end

    log =
      capture_log(fn ->
        assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)

        assert result.reasons == %{
                 "canvas.cards_only_in_state.before_2026_12" => 22,
                 "canvas.board_only_in_body.since_2026_12" => 1,
                 "text.text_on_both_sides.since_2026_12" => 21
               }

        assert result.unexplained == 44
      end)

    lines = log |> String.split("\n") |> Enum.filter(&(&1 =~ "body drift audit mismatch"))
    assert Enum.count(lines, &(&1 =~ "drift_reason=cards_only_in_state")) == 20
    assert Enum.count(lines, &(&1 =~ "created=before_2026_12")) == 20
    for n <- [rare, keys | texts], do: assert(log =~ HMAC.hash_id(n.id))
  end

  # The key order once skipped names like `yes` (#3139), so the state's text
  # lacks the property while the stored body still shows it.
  test "a property only the stored body shows has its own reason and count",
       %{user: user, vault: vault} do
    n = note(user, vault, "P/prop.md", "---\nc: 3\n---\nbody\n")
    {:ok, raw} = Engram.Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(n.id) end)
    {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "yes", "1")
    {:ok, state} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, n.id)
    Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
    drift!(user, n.id, "---\n\"yes\": SECRET\nc: 3\n---\nbody\n")

    # Two properties, one the state never held, beside other text: in the trash.
    both = note(user, vault, "P/both.md", "a\n")
    drift!(user, both.id, "---\nSECRETa: 1\nSECRETb: 2\n---\nother\n")
    trash!(user, vault, "P/both.md")
    odd = note(user, vault, "P/odd.md", "---\na: 1\n---\nb\n")
    drift!(user, odd.id, "---\na: {{x}}: y\n  z\n---\nb\n")

    log =
      capture_log(fn ->
        assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)

        assert %{
                 at_risk: 2,
                 property_only_in_body: 1,
                 property_and_text_differ: 0,
                 properties_only_in_body: 1,
                 properties_unshown: 1,
                 properties_unreadable: 1
               } = result

        assert %{
                 at_risk: 1,
                 property_only_in_body: 1,
                 property_and_text_differ: 1,
                 properties_only_in_body: 2,
                 properties_unshown: 0,
                 properties_unreadable: 0
               } = result.trashed
      end)

    assert log =~ "drift_reason=property_only_in_body"
    assert log =~ "properties_unshown=1"
    refute log =~ "SECRET"
  end

  # The room the old REST path left: a device reads the maps, never that text.
  test "a board the state holds only as old text shows empty on a device",
       %{user: user, vault: vault} do
    json = ~s({"nodes":[{"id":"n1","type":"text","text":"a"}],"edges":[]})
    n = note(user, vault, "R/old.canvas", json)
    {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, json)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, n.id)
    Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
    drift!(user, n.id, json)

    log =
      capture_log(fn ->
        assert {:ok, %{canvas_shown_empty: 1, canvas_board_only_in_body: 0} = result} =
                 BodyDriftAudit.run(user_id: user.id)

        assert %{unexplained: 0, at_risk: 0, classes: %{canvas_format_only: 1}} = result
      end)

    # Named once, so a repaired board can be traced, but no gate failed.
    assert [line] =
             log
             |> String.split("\n")
             |> Enum.filter(&(&1 =~ "body drift audit canvas shown empty"))

    assert line =~ "note_hmac=#{HMAC.hash_id(n.id)}"
    assert line =~ "reason=canvas_shown_empty"
    refute log =~ "mismatch"
    refute log =~ n.id
    refute log =~ "R/old"
  end

  test "a live note with no state, no tail and a body is the read-switch blocker",
       %{user: user, vault: vault} do
    n = note(user, vault, "C/Legacy.md", "legacy body\n")

    Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)

    assert {:ok, %{null_state_with_content: 1, compared: 0}} =
             BodyDriftAudit.run(user_id: user.id)
  end

  test "a comment only the stored YAML holds fails its own gate", %{user: user, vault: vault} do
    n = note(user, vault, "F/Comment.md", "---\na: 1\n---\nbody\n")
    drift!(user, n.id, "---\n# SECRET\na: 1\n---\nbody\n")

    log =
      capture_log(fn ->
        assert {:ok, %{frontmatter_lost_comment: 1, unexplained: 0}} =
                 BodyDriftAudit.run(user_id: user.id)
      end)

    assert log =~ "reason=frontmatter_lost_comment"
    assert log =~ "note_hmac=#{HMAC.hash_id(n.id)}"
    refute log =~ "SECRET"
    refute log =~ n.id
  end

  test "a failing gate names its first 20 notes, hashed, and counts them all",
       %{user: user, vault: vault} do
    ids =
      for i <- 1..21 do
        n = note(user, vault, "N/#{i}.md", "legacy\n")
        Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
        n.id
      end

    log =
      capture_log(fn ->
        assert {:ok, %{null_state_with_content: 21}} =
                 BodyDriftAudit.run(user_id: user.id, pause_ms: 0)
      end)

    assert length(String.split(log, "reason=null_state_with_content")) == 21
    assert Enum.count(ids, &(log =~ HMAC.hash_id(&1))) == 20
    refute Enum.any?(ids, &(log =~ &1))
  end

  # Kind comes from the path: without one, a markdown note would count as
  # not projectable and pass unread.
  test "a note with no path is an error, not a pass", %{user: user, vault: vault} do
    n = note(user, vault, "P/Lost.md", "body\n")

    Repo.update_all(
      from(x in Engram.Notes.Note, where: x.id == ^n.id),
      [set: [path_ciphertext: nil, path_nonce: nil, name_ciphertext: nil, name_nonce: nil]],
      skip_tenant_check: true
    )

    log =
      capture_log(fn ->
        assert {:ok, %{errors: %{no_path: 1}, not_projectable: 0}} =
                 BodyDriftAudit.run(user_id: user.id)
      end)

    assert log =~ "reason=unreadable"
    assert log =~ HMAC.hash_id(n.id)
  end

  # No state, only update-log rows: the checkpoint refuses a doc that projects
  # nothing (`:no_crdt_state`), so the stored body stays the only copy.
  describe "no state, a tail" do
    test "a board only the stored body holds fails a gate", %{user: user, vault: vault} do
      card = ~s({"nodes":[{"id":"n1","type":"text","text":"a","x":0,"y":0}],"edges":[]})
      %{id: id} = note(user, vault, "Board.canvas", card)

      doc = CrdtBridge.new_doc()
      keys = ~s({"metadata":{"version":"1.0"},"nodes":[],"edges":[]})
      :ok = CanvasCodec.seed_into(doc, keys)
      tail_only!(user, vault, id, doc)
      :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, id, doc)

      assert {:ok, %{null_state_with_content: 1, tail_only: 0}} = audit(user)
    end

    test "a text only the stored body holds fails a gate", %{user: user, vault: vault} do
      %{id: id} = note(user, vault, "Plain.md", "the only copy\n")
      tail_only!(user, vault, id, CrdtBridge.new_doc())

      assert {:ok, %{null_state_with_content: 1, tail_only: 0}} = audit(user)
    end

    test "with no stored body (a genesis row) is tail_only", %{user: user, vault: vault} do
      %{id: id} = note(user, vault, "Genesis.md", "")
      tail_only!(user, vault, id, CrdtBridge.new_doc())

      assert {:ok, %{null_state_with_content: 0, tail_only: 1}} = audit(user)
    end

    defp audit(user), do: BodyDriftAudit.run(user_id: user.id, pause_ms: 0)

    # Drops the note's state and leaves `doc` as its one update-log row.
    defp tail_only!(user, vault, note_id, doc) do
      Engram.Fixtures.write_note_body!(note_id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
      {:ok, update} = Yex.encode_state_as_update(doc)
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, note_id)

      Repo.insert!(
        %CrdtUpdateLog{
          note_id: note_id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        },
        skip_tenant_check: true
      )
    end
  end

  # A restore reads the stored body, so the trash is gated like a live note.
  describe "trashed notes" do
    # Counts the notes this test just made in the coverage numbers.
    @now [pause_ms: 0, settle_s: 0]

    test "are counted apart from the live ones", %{user: user, vault: vault} do
      note(user, vault, "T/Live.md", "live\n")
      note(user, vault, "T/Dead.md", "dead\n")
      trash!(user, vault, "T/Dead.md")

      assert {:ok, result} = BodyDriftAudit.run(user_id: user.id, pause_ms: 0)
      assert %{live: 1, scanned: 1, matched: 1, kinds: %{text: %{notes: 1}}} = result
      assert %{total: 1, scanned: 1, matched: 1, unexplained: 0} = result.trashed
    end

    test "with text only in the stored body fail a gate, and no live one",
         %{user: user, vault: vault} do
      n = note(user, vault, "T/Only.md", "SECRET only copy\n")
      trash!(user, vault, "T/Only.md")
      Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)

      log =
        capture_log(fn ->
          assert {:ok, result} = BodyDriftAudit.run(user_id: user.id, pause_ms: 0)
          assert %{live: 0, scanned: 0, null_state_with_content: 0} = result
          assert %{total: 1, scanned: 1, null_state_with_content: 1} = result.trashed
        end)

      assert log =~ "reason=trashed_null_state_with_content"
      assert log =~ HMAC.hash_id(n.id)
      refute log =~ n.id
      refute log =~ "SECRET"
    end

    test "that drifted are unexplained, in the trashed counts only",
         %{user: user, vault: vault} do
      n = note(user, vault, "T/Drift.md", "the real body\n")
      trash!(user, vault, "T/Drift.md")
      drift!(user, n.id, "another body\n")

      assert {:ok, %{unexplained: 0, trashed: %{unexplained: 1}}} =
               BodyDriftAudit.run(user_id: user.id, pause_ms: 0)
    end

    test "already stripped have nothing to lose and count as no_body",
         %{user: user, vault: vault} do
      n = note(user, vault, "T/Purged.md", "purged\n")
      trash!(user, vault, "T/Purged.md")
      strip!(user, n.id)

      assert {:ok, %{trashed: %{total: 1, scanned: 0, no_body: 1}}} =
               BodyDriftAudit.run(user_id: user.id, pause_ms: 0)
    end

    test "stripped or deleted for good between the page and the read are no errors",
         %{user: user, vault: vault} do
      ids =
        for i <- 1..3 do
          n = note(user, vault, "T/#{i}.md", "n#{i}\n")
          trash!(user, vault, "T/#{i}.md")
          n.id
        end

      # All three are on the page; the first one's compare removes the others.
      [_first, stripped, deleted] = Enum.sort(ids)

      once_on_derive(fn ->
        strip!(user, stripped)
        delete_row!(deleted)
      end)

      assert {:ok, %{met: 3, gone: 1, errors: errors, trashed: trashed}} =
               BodyDriftAudit.run(user_id: user.id, pause_ms: 0)

      assert %{scanned: 1, matched: 1, no_body: 1, total: 2} = trashed
      assert {errors, trashed.errors} == {%{}, %{}}
    end

    test "a live note deleted for good mid-run is gone too", %{user: user, vault: vault} do
      ids = for i <- 1..2, do: note(user, vault, "L/#{i}.md", "n#{i}\n").id
      [_first, deleted] = Enum.sort(ids)
      once_on_derive(fn -> delete_row!(deleted) end)

      assert {:ok, %{scanned: 1, live: 1, gone: 1, errors: errors}} =
               BodyDriftAudit.run(user_id: user.id, pause_ms: 0)

      assert errors == %{}
    end

    # Met once, wherever it is when it is read (review of 6166ec37c).
    test "a note restored or trashed during the run is still scanned, once",
         %{user: user, vault: vault} do
      ids = for i <- 1..4, do: note(user, vault, "Q/#{i}.md", "n#{i}\n").id
      [_first, restored, trashed, _last] = Enum.sort(ids)
      Engram.Fixtures.trash_notes!(restored)

      once_on_derive(fn ->
        move!(restored, nil)
        Engram.Fixtures.trash_notes!(trashed)
      end)

      assert {:ok, r} = BodyDriftAudit.run([user_id: user.id, batch: 1] ++ @now)
      assert %{met: 4, scanned: 3, live: 3, trashed: %{scanned: 1, total: 1}} = r
      assert %{total: 4, met_total: 4, total_end: 4} = r
    end

    test "a note restored after every live note was read is still scanned",
         %{user: user, vault: vault} do
      note(user, vault, "Q/Live.md", "live\n")

      ids =
        for i <- 1..2 do
          n = note(user, vault, "Q/#{i}.md", "n#{i}\n")
          trash!(user, vault, "Q/#{i}.md")
          n.id
        end

      [_first, restored] = Enum.sort(ids)
      on_nth_derive(2, fn -> move!(restored, nil) end)

      assert {:ok, r} = BodyDriftAudit.run(user_id: user.id, batch: 1, pause_ms: 0)
      assert r.scanned + r.trashed.scanned == 3
    end

    test "limit and after_id resume across live and trashed notes",
         %{user: user, vault: vault} do
      ids = for i <- 1..3, do: note(user, vault, "R/#{i}.md", "n#{i}\n").id
      [_a, b, c] = Enum.sort(ids)
      Engram.Fixtures.trash_notes!(b)

      assert {:ok, %{scanned: 1, last_id: ^b, trashed: %{scanned: 1}}} =
               BodyDriftAudit.run(user_id: user.id, limit: 2, pause_ms: 0)

      assert {:ok, %{scanned: 1, last_id: ^c, trashed: %{scanned: 0}}} =
               BodyDriftAudit.run(user_id: user.id, after_id: b, pause_ms: 0)
    end

    # `unmet`: `total` less `met_total`.
    test "a note deleted for good after it was met cannot hide one that was not",
         %{user: user, vault: vault} do
      ids = for i <- 1..3, do: note(user, vault, "U/#{i}.md", "n#{i}\n").id
      [first, _second, never_met] = Enum.sort(ids)

      # The third goes before its page, the first after it was met: counts
      # taken at the end alone would agree.
      on_nth_derive(2, fn ->
        delete_row!(first)
        delete_row!(never_met)
      end)

      assert {:ok, %{total: 3, met_total: 2, total_end: 1}} =
               BodyDriftAudit.run([user_id: user.id, batch: 1] ++ @now)
    end

    test "a note created during the run is in no coverage number", %{user: user, vault: vault} do
      note(user, vault, "U/Old.md", "old\n")
      once_on_derive(fn -> note(user, vault, "U/New.md", "new\n") end)

      assert {:ok, %{total: 1, met_total: 1, total_end: 1, live: 2}} =
               BodyDriftAudit.run([user_id: user.id, batch: 1] ++ @now)
    end

    # A transaction open for longer than `settle_s:` could commit a note that
    # is met without being in `total`.
    test "the start count waits for a quiet database", %{user: user, vault: vault} do
      note(user, vault, "W/One.md", "one\n")
      on_exit(&FakePressure.reset/0)
      FakePressure.set(%{xact_s: 400})
      hop = [user_id: user.id, hold_ms: 1, stop?: fn -> true end] ++ @now

      assert {:stopped, %{"total" => 0, "cutoff" => nil} = held} =
               BodyDriftAudit.advance(BodyDriftAudit.new(), hop)

      FakePressure.reset()

      assert {:stopped, %{"total" => 1, "met_total" => 1}} = BodyDriftAudit.advance(held, hop)
    end

    test "but not for ever, over any number of hops, and says so",
         %{user: user, vault: vault} do
      note(user, vault, "W/One.md", "one\n")
      on_exit(&FakePressure.reset/0)
      FakePressure.set(%{xact_s: 400})
      hop = [user_id: user.id, hold_ms: 1, stop?: fn -> true end] ++ @now

      assert {:stopped, %{"total" => 0} = held} =
               BodyDriftAudit.advance(BodyDriftAudit.new(), [begin_wait_ms: 200] ++ hop)

      Process.sleep(200)

      log =
        capture_log(fn ->
          # The first hop's limit counts, not this one's.
          assert {:stopped, %{"total" => 1, "met" => 0}} =
                   BodyDriftAudit.advance(held, [begin_wait_ms: 60_000] ++ hop)
        end)

      assert log =~ "body drift audit counted under pressure"
      assert log =~ "reason=long_xact"
    end

    defp trash!(user, vault, path), do: :ok = Notes.delete_note(user, vault, path)

    defp strip!(user, id),
      do: Repo.with_tenant!(user.id, fn -> HardDelete.strip_rows!(user.id, [id]) end)

    defp delete_row!(id) do
      {1, _} = Repo.delete_all(from(n in Note, where: n.id == ^id), skip_tenant_check: true)
    end

    defp move!(id, deleted_at) do
      {1, _} =
        Repo.update_all(from(n in Note, where: n.id == ^id), [set: [deleted_at: deleted_at]],
          skip_tenant_check: true
        )
    end

    defp once_on_derive(fun), do: on_nth_derive(1, fun)

    defp on_nth_derive(nth, fun) do
      calls = :counters.new(1, [])

      on_derive(fn ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) == nth, do: fun.()
      end)
    end

    # Runs `fun` in the scanning process on every derived note.
    defp on_derive(fun) do
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:engram, :nif, :call, :stop],
          fn _event, _measurements, meta, _config -> if meta.nif == :crdt_text, do: fun.() end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
    end
  end

  test "an unreadable state is an error by reason, and the run goes on",
       %{user: user, vault: vault} do
    bad = note(user, vault, "D/Bad.md", "x\n")
    note(user, vault, "D/Good.md", "y\n")

    Engram.Fixtures.write_note_body!(bad.id,
      crdt_state_ciphertext: :crypto.strong_rand_bytes(48),
      crdt_state_nonce: :crypto.strong_rand_bytes(12)
    )

    assert {:ok, %{scanned: 2, matched: 1, errors: %{decrypt: 1}}} =
             BodyDriftAudit.run(user_id: user.id)
  end

  test "limit and after_id resume in id order", %{user: user, vault: vault} do
    ids = for i <- 1..3, do: note(user, vault, "E/#{i}.md", "n#{i}\n").id
    [_a, b, c] = Enum.sort(ids)

    assert {:ok, %{scanned: 2, last_id: ^b}} =
             BodyDriftAudit.run(user_id: user.id, limit: 2, batch: 1, pause_ms: 0)

    assert {:ok, %{scanned: 1, last_id: ^c}} =
             BodyDriftAudit.run(user_id: user.id, after_id: b, pause_ms: 0)

    assert {:ok, %{scanned: 0}} = BodyDriftAudit.run(user_id: user.id, after_id: c)
  end

  test "run/1 writes nothing", %{user: user, vault: vault} do
    before = Engram.Fixtures.raw_note!(note(user, vault, "F/Same.md", "same\n").id)

    assert {:ok, %{matched: 1}} = BodyDriftAudit.run(user_id: user.id)

    after_run = Engram.Fixtures.raw_note!(before.id)
    assert after_run.content_ciphertext == before.content_ciphertext
    assert after_run.crdt_state_ciphertext == before.crdt_state_ciphertext
    assert after_run.updated_at == before.updated_at
  end
end
