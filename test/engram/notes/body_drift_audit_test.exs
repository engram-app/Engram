defmodule Engram.Notes.BodyDriftAuditTest do
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Notes
  alias Engram.Notes.{BodyDriftAudit, CrdtRegistry}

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
             null_state_with_content: 0,
             errors: errors,
             kinds: %{text: %{notes: 2}, other: %{notes: 1}},
             decode: %{"<4KB" => %{notes: 2}}
           } = result

    assert errors == %{}
  end

  test "a drifted body is a mismatch: counted, its id only as an HMAC, no text logged",
       %{user: user, vault: vault} do
    n = note(user, vault, "B/Drift.md", "the real body\n")
    note(user, vault, "B/Fine.md", "fine\n")
    drift!(user, n.id, "SECRET drifted body\n")

    log =
      capture_log(fn ->
        assert {:ok, result} = BodyDriftAudit.run(user_id: user.id)
        assert %{compared: 2, matched: 1, mismatched: 1} = result
        assert result.mismatches == %{{:text, "<4KB"} => 1}
        assert result.mismatch_ids == [HMAC.hash_id(n.id)]
      end)

    refute log =~ n.id
    refute log =~ "SECRET"
    refute log =~ "real body"
    refute log =~ "Drift.md"
  end

  test "a live note with no state, no tail and a body is the read-switch blocker",
       %{user: user, vault: vault} do
    n = note(user, vault, "C/Legacy.md", "legacy body\n")

    Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)

    assert {:ok, %{null_state_with_content: 1, compared: 0}} =
             BodyDriftAudit.run(user_id: user.id)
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
