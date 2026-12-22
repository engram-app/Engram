defmodule Engram.Notes.BodyDriftAuditTest do
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Notes
  alias Engram.Notes.{BodyDriftAudit, CanvasCodec, CrdtBridge, CrdtCheckpoint}
  alias Engram.Notes.{CrdtRegistry, CrdtUpdateLog}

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
