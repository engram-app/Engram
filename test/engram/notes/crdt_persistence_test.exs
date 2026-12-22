defmodule Engram.Notes.CrdtPersistenceTest do
  use Engram.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtPersistence, CrdtUpdateLog, Note}
  alias Yex.Sync.SharedDoc

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "CrdtPersist", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "p.md", "content" => "base"}, actor: "api")

    %{user: user, vault: vault, note: note}
  end

  # ── Schema-level gate: assert the table columns exist ─────────────────────

  test "crdt_update_log table has all required columns" do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT column_name, data_type, is_nullable
        FROM information_schema.columns
        WHERE table_name = 'crdt_update_log'
          AND column_name IN (
            'id', 'note_id', 'user_id', 'vault_id',
            'update_ciphertext', 'update_nonce', 'inserted_at'
          )
        ORDER BY column_name
        """,
        []
      )

    found = Enum.map(rows, &hd/1) |> MapSet.new()

    assert MapSet.member?(found, "id")
    assert MapSet.member?(found, "note_id")
    assert MapSet.member?(found, "user_id")
    assert MapSet.member?(found, "vault_id")
    assert MapSet.member?(found, "update_ciphertext")
    assert MapSet.member?(found, "update_nonce")
    assert MapSet.member?(found, "inserted_at")
  end

  test "inserted_at column is timestamptz (not timestamp)", _ctx do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT column_name, data_type
        FROM information_schema.columns
        WHERE table_name = 'crdt_update_log'
          AND column_name = 'inserted_at'
        """,
        []
      )

    assert [[_col, "timestamp with time zone"]] = rows
  end

  # ── bind/3 loads persisted snapshot ───────────────────────────────────────

  test "bind/3 loads the persisted snapshot into a fresh doc", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    doc = CrdtBridge.new_doc()
    _state = CrdtPersistence.bind(st, note.id, doc)

    assert CrdtBridge.text_of(doc) == "base"
  end

  # #852. bind/3 used to swallow a decrypt FAILURE through the same catch-all
  # clause as "no snapshot yet", so an undecryptable snapshot silently started a
  # fresh lineage: the tail replays onto an empty doc, the room looks converged,
  # and the next checkpoint writes that truncated doc back over the real content.
  # A transient failure (DEK cache miss, a read mid-rotation) would have become
  # permanent data loss. Notes.maybe_merge_crdt/4 already refused on the same
  # signal; this aligns bind/3 with it.
  test "bind/3 REFUSES to bind when the crdt_state snapshot cannot be decrypted", ctx do
    %{user: user, note: note} = ctx

    # Flip a byte so AEAD verification fails — the same shape a wrong-DEK or
    # mid-rotation read presents as.
    <<first, rest::binary>> = note.crdt_state_ciphertext
    tampered = <<:erlang.bxor(first, 0xFF), rest::binary>>

    Repo.with_tenant(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: tampered)
    end)

    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    doc = CrdtBridge.new_doc()

    capture_log(fn ->
      assert_raise RuntimeError, ~r/crdt_state decrypt failed/, fn ->
        CrdtPersistence.bind(st, note.id, doc)
      end
    end)

    # The doc must be left EMPTY rather than seeded with a fresh lineage —
    # that empty-but-plausible doc is the thing a later checkpoint would
    # have written back over the note body.
    assert CrdtBridge.text_of(doc) == ""
  end

  # Same policy one step later: a snapshot that decrypts but is not a Yjs
  # update must fail the room start loudly, never bind an empty doc that a
  # later checkpoint would write back over the body.
  test "bind/3 REFUSES to bind when the snapshot decrypts but does not apply", ctx do
    %{user: user, note: note} = ctx
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(<<255, 254, 253, 0, 1, 2>>, user, note.id)

    Repo.with_tenant(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id,
        crdt_state_ciphertext: ct,
        crdt_state_nonce: nonce
      )
    end)

    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    capture_log(fn ->
      assert_raise RuntimeError, ~r/snapshot does not apply/, fn ->
        CrdtPersistence.bind(st, note.id, CrdtBridge.new_doc())
      end
    end)
  end

  # The legitimate half of the same branch must keep working: a note that has
  # never been checkpointed has no snapshot at all, and that is not an error.
  test "bind/3 still binds a note with no snapshot (nil ciphertext)", ctx do
    %{user: user, note: note} = ctx

    Repo.with_tenant(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
    end)

    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    doc = CrdtBridge.new_doc()

    assert %{user: _} = CrdtPersistence.bind(st, note.id, doc)
  end

  test "bind/3 returns state map with resolved :user cached", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    doc = CrdtBridge.new_doc()
    returned = CrdtPersistence.bind(st, note.id, doc)

    assert %{user: cached_user} = returned
    assert cached_user.id == user.id
  end

  test "bind/3 does NOT seed the doc from notes.content", ctx do
    %{user: user, vault: vault} = ctx
    # The server used to seed a bound room from `notes.content`, which made it a
    # THIRD writer of note content alongside the client and the disk flush.
    # Reconciling three representations is the shape of every "which copy is
    # authoritative" bug in this codebase, so the seed is gone: the doc is the
    # only authority and `notes.content` is a derived projection.
    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "seed.md", "content" => "hello world"},
        actor: "api"
      )

    # Force the legacy shape the seed existed for: plaintext present, CRDT state
    # absent. `upsert_note` no longer produces this state (see the test below),
    # so it has to be constructed by hand.
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    assert CrdtBridge.text_of(doc) == ""
  end

  test "a plaintext write leaves the body in the note's persisted CRDT state", ctx do
    %{user: user, vault: vault} = ctx
    # THIS is what makes removing the bind seed safe. upsert_note merges the
    # incoming plaintext into the persisted CRDT state roomlessly
    # (doc_from_state -> replay_tail -> merge_plaintext_*), so a device that has
    # never CRDT-edited the note still receives the body over the handshake —
    # without the server ever writing into a bound room.
    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "written.md", "content" => "hello world"},
        actor: "api"
      )

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    # `==`, not `=~`: full-body doubling is a previously-shipped failure mode of
    # this merge path, and `=~` passes on "hello worldhello world".
    assert CrdtBridge.text_of(doc) == "hello world"
  end

  test "bind/3 does NOT seed from content when a tail-log exists (no double-seed)", ctx do
    %{user: user, vault: vault} = ctx
    # crdt_state snapshot is absent, but a tail-log update already represents the
    # note's CRDT history. Seeding from notes.content here would duplicate text
    # (content + tail). The tail-log is authoritative — content must NOT be added.
    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "tail.md", "content" => "PLAINTEXT"},
        actor: "api"
      )

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}

    # Append a tail-log update that sets the CRDT text to a distinct value.
    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "TAIL")
    seed_doc = CrdtBridge.new_doc()
    _ = CrdtPersistence.update_v1(st, upd, note2.id, seed_doc)

    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    # Only the tail-log content — notes.content ("PLAINTEXT") was not seeded on top.
    text = CrdtBridge.text_of(doc)
    assert text == "TAIL"
    refute text =~ "PLAINTEXT"
  end

  test "bind/3 does not seed when content is empty (fresh, blank note)", ctx do
    %{user: user, vault: vault} = ctx

    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "blank.md", "content" => ""}, actor: "api")

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    assert CrdtBridge.text_of(doc) == ""
  end

  test "bind/3 does NOT ingest a .canvas note's JSON as markdown body (structural, client-seeded)",
       ctx do
    %{user: user, vault: vault} = ctx
    # A canvas note stores structural data (Y.Map nodes/edges) client-side; its
    # notes.content is raw .canvas JSON. Seeding it through the markdown frontmatter
    # codec would diff the whole JSON into the body Y.Text — corrupting the doc.
    # Canvas rooms are client-seeded, so bind must NOT seed the body from content.
    canvas_json = ~s({"nodes":[{"id":"n1","type":"text","text":"hi"}],"edges":[]})

    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "board.canvas", "content" => canvas_json},
        actor: "api"
      )

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    assert CrdtBridge.body_of(doc) == ""
  end

  test "bind/3 does NOT resurrect notes.content over an empty-projecting snapshot (#1087 class)",
       ctx do
    %{user: user, vault: vault} = ctx
    # crdt_state holds an EMPTY-doc snapshot while notes.content is non-empty.
    # The server used to treat the plaintext row as the source of truth here and
    # seed the doc from it — which is precisely what made it a third writer.
    # The doc is now authoritative even when it projects empty: this divergence
    # is only constructible by hand, because the write path merges plaintext
    # INTO the CRDT state (see "a plaintext write leaves the body in the note's
    # persisted CRDT state").
    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "empty-snap.md", "content" => "real body"},
        actor: "api"
      )

    {:ok, empty_state} = Yex.encode_state_as_update(CrdtBridge.new_doc())
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(empty_state, user, note2.id)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: ct,
          crdt_state_nonce: nonce
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    assert CrdtBridge.text_of(doc) == ""
  end

  test "bind/3 does NOT seed when the snapshot projects empty AND content is empty (bare genesis row)",
       ctx do
    %{user: user, vault: vault} = ctx

    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "bare-genesis.md", "content" => ""},
        actor: "api"
      )

    {:ok, empty_state} = Yex.encode_state_as_update(CrdtBridge.new_doc())
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(empty_state, user, note2.id)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: ct,
          crdt_state_nonce: nonce
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    assert CrdtBridge.text_of(doc) == ""
  end

  test "bind/3 does NOT seed over a snapshot whose tail carries a legit clear (delete-all survives)",
       ctx do
    %{user: user, vault: vault} = ctx
    # A tail row that cleared the text: doc projects empty AFTER hydration, but
    # applied != [] — the clear is CRDT history, not a missing seed. Content
    # must NOT resurrect.
    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "cleared.md", "content" => "STALE"},
        actor: "api"
      )

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}

    # Tail: insert then delete-all on ONE lineage → projects empty.
    {:ok, %{state: with_text}} = CrdtBridge.merge_plaintext(nil, "TO CLEAR")
    {:ok, %{state: tail_update}} = CrdtBridge.merge_plaintext(with_text, "")
    seed_doc = CrdtBridge.new_doc()
    _ = CrdtPersistence.update_v1(st, tail_update, note2.id, seed_doc)

    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    text = CrdtBridge.text_of(doc)
    refute text =~ "STALE"
  end

  test "bind/3 does NOT resurrect notes.content over a frontmatter-only snapshot",
       ctx do
    %{user: user, vault: vault} = ctx
    # Frontmatter-only snapshot: text_of projects non-empty ("---\n...") but the
    # BODY is empty — the seed discriminator must be body-emptiness, or this
    # shape keeps serving a bodyless STEP2 while the row holds the body.
    {:ok, note2} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "fm-only.md",
          "content" => "---\ntitle: x\n---\nreal body"
        },
        actor: "api"
      )

    {:ok, %{state: fm_only}} = CrdtBridge.merge_plaintext(nil, "---\ntitle: x\n---\n")
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(fm_only, user, note2.id)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note2.id,
          crdt_state_ciphertext: ct,
          crdt_state_nonce: nonce
        )
      end)

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    # The snapshot is authoritative even when it disagrees with notes.content.
    # This divergence is only constructible by hand now: the write path merges
    # plaintext INTO the CRDT state, so the two cannot drift apart in
    # production. Seeding from content here is what made the server a third
    # writer, and the #1087 empty-STEP2 class came from trying to guess which
    # of the two representations was right.
    refute CrdtBridge.text_of(doc) =~ "real body"
  end

  # ── update_v1/4 writes encrypted log row ──────────────────────────────────

  test "update_v1/4 appends an encrypted, decryptable log row", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    # Produce a real Yjs v1 update binary
    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "x")

    doc = CrdtBridge.new_doc()
    _st2 = CrdtPersistence.update_v1(st, upd, note.id, doc)

    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(
          from(l in CrdtUpdateLog, where: l.note_id == ^note.id, order_by: [asc: l.inserted_at])
        )
      end)

    [row] = rows

    # The row must be ciphertext — not the raw update binary
    refute row.update_ciphertext == upd

    # But it must decrypt back to the original update using the note-shaped struct
    raw_note = %Note{
      id: note.id,
      dek_version: Crypto.row_version_aad_bound(),
      crdt_state_ciphertext: row.update_ciphertext,
      crdt_state_nonce: row.update_nonce
    }

    assert {:ok, ^upd} = Crypto.decrypt_crdt_state(raw_note, user)
  end

  test "update_v1/4 fans out the update over the vault sync channel", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "hello fanout")

    # Simulate the room: SharedDoc applies the update BEFORE calling update_v1,
    # so head_marker(doc) reflects post-apply state.
    doc = CrdtBridge.new_doc()
    :ok = Yex.apply_update(doc, upd)

    topic = "sync:#{user.id}:#{note.vault_id}"
    EngramWeb.Endpoint.subscribe(topic)

    _st2 = CrdtPersistence.update_v1(st, upd, note.id, doc)

    assert_receive %Phoenix.Socket.Broadcast{
      topic: ^topic,
      event: "note_yjs_update",
      payload: %{"note_id" => note_id, "b64" => b64, "head" => head, "seq" => seq}
    }

    assert note_id == note.id
    assert {:ok, ^upd} = Base.decode64(b64)
    assert is_binary(head) and head != ""
    assert head == Engram.Notes.CrdtTransport.head_marker(doc)
    # gap-heal (Phase D2): carries the note's current vault-global change
    # seq (the same field `list_changes_by_seq` orders by) so a device can
    # detect a missed/reordered live op and self-heal via catch-up.
    assert seq == note.seq
  end

  test "update_v1/4 fans out the correct seq when crdt_head is already nil (select: 0-rows fallback)",
       ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    # A freshly-created note's crdt_head is nil (only ever set later by the
    # transport self-heal read path), so the seq-fetching update_all's
    # `not is_nil(n.crdt_head)` guard matches ZERO rows here and update_v1
    # must fall back to a select-only query to still surface the seq.
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note.id) end)
    assert raw_note.crdt_head == nil

    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "zero rows fallback")
    doc = CrdtBridge.new_doc()
    :ok = Yex.apply_update(doc, upd)

    topic = "sync:#{user.id}:#{note.vault_id}"
    EngramWeb.Endpoint.subscribe(topic)

    _st2 = CrdtPersistence.update_v1(st, upd, note.id, doc)

    assert_receive %Phoenix.Socket.Broadcast{
      topic: ^topic,
      event: "note_yjs_update",
      payload: %{"seq" => seq}
    }

    assert seq == note.seq
  end

  test "update_v1/4 fans out the correct seq via update_all select: when crdt_head is set (non-empty rows)",
       ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    # Simulate a note whose crdt_head cache is populated (set by the transport
    # self-heal read path) BEFORE this live delta arrives — the common hot-path
    # shape the `select: n.seq` clause targets: the update_all both
    # invalidates crdt_head AND returns the row's seq in one query.
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.update_all(from(n in Note, where: n.id == ^note.id), set: [crdt_head: "stale-head"])
      end)

    Engram.Fixtures.mirror_body!(note.id)

    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "returning path")
    doc = CrdtBridge.new_doc()
    :ok = Yex.apply_update(doc, upd)

    topic = "sync:#{user.id}:#{note.vault_id}"
    EngramWeb.Endpoint.subscribe(topic)

    _st2 = CrdtPersistence.update_v1(st, upd, note.id, doc)

    assert_receive %Phoenix.Socket.Broadcast{
      topic: ^topic,
      event: "note_yjs_update",
      payload: %{"seq" => seq}
    }

    assert seq == note.seq

    # The stale head cache was invalidated by the same update_all.
    {:ok, updated} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note.id) end)
    assert updated.crdt_head == nil
  end

  test "update_v1/4 with cached user does not hit Accounts.get_user!", ctx do
    %{user: user, note: note} = ctx
    # Bind first so the cached user is in the state
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    doc = CrdtBridge.new_doc()
    st2 = CrdtPersistence.bind(st, note.id, doc)

    # The returned state must have a cached user
    assert Map.has_key?(st2, :user)

    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "y")
    _st3 = CrdtPersistence.update_v1(st2, upd, note.id, doc)

    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(
          from(l in CrdtUpdateLog,
            where: l.note_id == ^note.id,
            order_by: [asc: l.inserted_at]
          )
        )
      end)

    # At least one row written
    assert rows != []
  end

  # ── round-trip: update → unbind snapshot → bind reconstructs ──────────────

  test "round-trip: write updates, unbind snapshots, fresh bind reconstructs text", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    # Bind to load the initial snapshot ("base")
    doc1 = CrdtBridge.new_doc()
    st1 = CrdtPersistence.bind(st, note.id, doc1)

    # Simulate incoming update: a merge from client
    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "base updated")
    _st2 = CrdtPersistence.update_v1(st1, upd, note.id, doc1)

    # Apply the update to doc1 as well so unbind snapshots the merged state
    :ok = Yex.apply_update(doc1, upd)

    # unbind should write the compacted snapshot to the notes row
    :ok = CrdtPersistence.unbind(st1, note.id, doc1)

    # Bind a fresh doc — it should reconstruct state from the snapshot
    doc2 = CrdtBridge.new_doc()
    _st3 = CrdtPersistence.bind(st, note.id, doc2)

    # The snapshot must contain the merged text
    assert CrdtBridge.text_of(doc2) =~ "base"
  end

  # ── security: tail-log rows are ciphertext, not plaintext ─────────────────

  test "tail-log rows store ciphertext, not plaintext Yjs binaries", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "secret content")
    doc = CrdtBridge.new_doc()
    _st2 = CrdtPersistence.update_v1(st, upd, note.id, doc)

    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(l in CrdtUpdateLog, where: l.note_id == ^note.id))
      end)

    [row] = rows

    # The raw ciphertext must not equal the plaintext update binary
    refute row.update_ciphertext == upd

    # A nonce must be present (13 bytes: format-1 prefix + 12-byte AES-GCM nonce)
    assert is_binary(row.update_nonce)
    assert byte_size(row.update_nonce) == 13
  end

  # ── unbind/3 writes snapshot ───────────────────────────────────────────────

  test "unbind/3 writes encrypted snapshot to the notes row", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    doc = CrdtBridge.new_doc()
    st1 = CrdtPersistence.bind(st, note.id, doc)

    # Modify the doc further
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())
    Yex.Text.insert(text, 0, "prefix ")

    :ok = CrdtPersistence.unbind(st1, note.id, doc)

    # Load fresh note row and decrypt crdt_state
    {:ok, raw_note} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.raw_note!(note.id)
      end)

    refute is_nil(raw_note.crdt_state_ciphertext)
    {:ok, snapshot} = Crypto.decrypt_crdt_state(raw_note, user)
    assert is_binary(snapshot)

    # Reconstruct doc from snapshot and verify text
    {:ok, check_doc} = CrdtBridge.doc_from_state(snapshot)
    final_text = CrdtBridge.text_of(check_doc)
    assert String.contains?(final_text, "prefix")
  end

  # ── replay_tail: corrupt/undecryptable rows are skipped with a warning ────

  test "bind/3 skips undecryptable tail-log row and emits a warning", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    # Insert a tail-log row with garbage ciphertext so decrypt will fail
    Repo.with_tenant(user.id, fn ->
      %CrdtUpdateLog{}
      |> CrdtUpdateLog.changeset(%{
        note_id: note.id,
        user_id: user.id,
        vault_id: note.vault_id,
        # Random garbage — not valid AES-GCM ciphertext under the user's DEK
        update_ciphertext: :crypto.strong_rand_bytes(64),
        update_nonce: :crypto.strong_rand_bytes(12)
      })
      |> Repo.insert!()
    end)

    doc = CrdtBridge.new_doc()

    log =
      capture_log(fn ->
        _state = CrdtPersistence.bind(st, note.id, doc)
      end)

    # The call must not crash and must emit a structured warning
    assert log =~ "crdt replay_tail decrypt failed"
    assert log =~ "note_id=#{note.id}"

    # The doc is still usable — the snapshot ("base") was loaded successfully
    assert is_binary(CrdtBridge.text_of(doc))
  end

  # ── frontmatter survives the plaintext WRITE path (not a bind-time seed) ──

  test "a plaintext write routes frontmatter into Y.Map, not body Y.Text", ctx do
    %{user: user, vault: vault} = ctx
    content = "---\ntitle: Hi\n---\nbody\n"

    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "fm_seed.md", "content" => content},
        actor: "api"
      )

    st = %{user_id: user.id, vault_id: note2.vault_id, note_id: note2.id}
    doc = CrdtBridge.new_doc()
    _returned = CrdtPersistence.bind(st, note2.id, doc)

    {fm_order, fm_values} = CrdtBridge.frontmatter_of(doc)

    # Frontmatter must be populated in the Y.Map — not silently dropped.
    assert fm_order != [], "frontmatter_order should be non-empty after the write"
    assert Map.has_key?(fm_values, "title"), "Y.Map must contain the 'title' key"

    # Body Y.Text must NOT contain the raw frontmatter block.
    body = CrdtBridge.body_of(doc)
    refute String.contains?(body, "---"), "raw frontmatter delimiters must not appear in body"
    assert String.contains?(body, "body"), "body content must be preserved"
  end

  # ── bind/3 self-heals legacy docs with fence inline in Y.Text ───────────

  test "bind heals a persisted doc whose body Y.Text still holds a frontmatter fence",
       %{user: user, note: note} do
    # Craft an illegal at-rest state: fence inline in the body Y.Text, empty Y.Map.
    doc = CrdtBridge.new_doc()
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())
    Yex.Text.insert(text, 0, "---\ntitle: Hi\n---\nbody\n")
    {:ok, state} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, note.id)

    Repo.with_tenant(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id,
        crdt_state_ciphertext: ct,
        crdt_state_nonce: nonce
      )
    end)

    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    bound = CrdtBridge.new_doc()
    CrdtPersistence.bind(st, note.id, bound)

    assert CrdtBridge.frontmatter_of(bound) == {["title"], %{"title" => "\"Hi\""}}
    assert CrdtBridge.body_of(bound) == "body\n"
  end

  # ── bind/3 replays tail-log after snapshot ────────────────────────────────

  test "bind/3 replays tail-log rows on top of the snapshot", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}

    # First bind (snapshot has "base")
    doc1 = CrdtBridge.new_doc()
    st1 = CrdtPersistence.bind(st, note.id, doc1)

    # Write an update to the tail-log but do NOT unbind (no snapshot flush)
    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "tail only edit")
    _st2 = CrdtPersistence.update_v1(st1, upd, note.id, doc1)

    # Now bind a fresh doc — it must replay the tail-log
    doc2 = CrdtBridge.new_doc()
    _st3 = CrdtPersistence.bind(st, note.id, doc2)

    # The fresh doc should have the tail-log update applied (converged)
    text = CrdtBridge.text_of(doc2)
    # Both "base" (from snapshot) and the tail merge should be in the doc
    assert is_binary(text)
    # After tail replay the doc has content from both sources
    assert String.length(text) > 0
  end

  # ── unbind/3 materializes trailing edits ─────────────────────────────────

  test "unbind materializes trailing edits into notes.content and bumps seq", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # Bind first to populate the crdt_state snapshot from notes.content
    st = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
    doc = CrdtBridge.new_doc()
    st1 = CrdtPersistence.bind(st, note.id, doc)

    # Record the original seq
    {:ok, raw_note} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.raw_note!(note.id)
      end)

    original_seq = raw_note.seq

    # Make a trailing edit that is NOT checkpointed
    :ok =
      CrdtBridge.diff_into_text(
        Yex.Doc.get_text(doc, CrdtBridge.text_name()),
        "trailing edit never checkpointed"
      )

    # unbind should materialize this trailing edit
    :ok = CrdtPersistence.unbind(st1, note.id, doc)

    # Verify the trailing edit made it into notes.content and seq was bumped
    {:ok, {:ok, updated}} =
      Repo.with_tenant(user.id, fn ->
        Crypto.maybe_decrypt_note_fields(Engram.Fixtures.raw_note!(note.id), user)
      end)

    assert updated.content =~ "trailing edit never checkpointed"
    assert updated.seq > original_seq
  end

  # ── bind/3 does NOT leak trap_exit into a bare test process ───────────────

  test "bind/3 called directly from a test process does not set trap_exit", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    doc = CrdtBridge.new_doc()

    # The guard relies on :"$initial_call" being absent in a bare test process.
    # Confirm the predicate holds: if this is nil, the guard will NOT set the flag.
    assert Process.get(:"$initial_call") == nil

    # Confirm the test process is not trapping exits before the call.
    assert Process.info(self(), :trap_exit) == {:trap_exit, false}

    # Call bind/3 directly (bare ExUnit test process — no :"$initial_call" in dict).
    _returned = CrdtPersistence.bind(st, note.id, doc)

    # The guard must have prevented the flag from being set.
    assert Process.info(self(), :trap_exit) == {:trap_exit, false}
  end

  # One keystroke is one statement: the tail insert, the crdt_head reset and
  # the seq read, plus with_tenant's begin/enter/exit/commit.
  test "update_v1/4 appends in one statement", ctx do
    %{user: user, note: note} = ctx
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id, user: user}
    {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "one statement")
    doc = CrdtBridge.new_doc()
    :ok = Yex.apply_update(doc, upd)

    {_, qs} =
      Engram.QueryRecorder.record(fn -> CrdtPersistence.update_v1(st, upd, note.id, doc) end)

    assert length(qs) == 5, Engram.QueryRecorder.format(qs)
  end

  # ── a live room: bind does not echo what it loaded ────────────────────────

  describe "a room started on an existing note" do
    alias Engram.Notes.CrdtRegistry

    setup %{user: user, vault: vault} do
      prev = Application.get_env(:engram, Engram.Notes.CrdtCheckpointTimer, [])
      on_exit(fn -> Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer, prev) end)
      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)
      %{topic: topic}
    end

    defp tail_count(user, note_id) do
      Repo.with_tenant!(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note_id), :count)
      end)
    end

    defp start_room(user, vault, note) do
      {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, note.id)
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      # Every update_v1 bind posted to itself is ahead of this call.
      _ = :sys.get_state(room)
      room
    end

    test "writes no tail row, pushes nothing and schedules no checkpoint", ctx do
      %{user: user, vault: vault, note: note} = ctx
      # A tail row too, so the replay has something to echo as well.
      {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "tail edit")
      st = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
      _ = CrdtPersistence.update_v1(st, upd, note.id, CrdtBridge.new_doc())
      assert_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}
      assert tail_count(user, note.id) == 1

      room = start_room(user, vault, note)

      assert tail_count(user, note.id) == 1
      refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 100

      assert %{settle_timer: nil, first_dirty_at: nil} =
               :sys.get_state(Engram.CheckpointInterleave.timer_of(room))
    end

    # The load is dropped by its transaction origin, not by counting: an edit
    # landing right after the start is the room's next update and must be
    # logged (a miscounted credit used to be able to swallow it).
    test "an edit right after the start is still logged", ctx do
      %{user: user, vault: vault, note: note} = ctx
      {:ok, %{state: upd}} = CrdtBridge.merge_plaintext(nil, "tail edit")
      st = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
      _ = CrdtPersistence.update_v1(st, upd, note.id, CrdtBridge.new_doc())

      room = start_room(user, vault, note)
      assert tail_count(user, note.id) == 1

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "E-")
        end)

      _ = :sys.get_state(room)
      assert tail_count(user, note.id) == 2
      assert_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}
    end

    # The #902 fence is the row the checkpoint transaction reads (plus the
    # snapshot fence on its write), so a tick reads the note once and opens one
    # transaction.
    test "a checkpoint tick reads the note once, in one transaction", ctx do
      %{user: user, vault: vault, note: note} = ctx

      Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
        settle_ms: 600_000,
        ceiling_ms: 600_000,
        eager_ms: 600_000
      )

      room = start_room(user, vault, note)
      timer = Engram.CheckpointInterleave.timer_of(room)

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "T-")
        end)

      _ = :sys.get_state(room)

      {_, qs} =
        Engram.QueryRecorder.record(fn ->
          send(timer, :tick)
          :sys.get_state(timer)
        end)

      report = Engram.QueryRecorder.format(qs)
      assert [_] = Enum.filter(qs, &(&1.source == "notes" and &1.sql =~ ~r/^SELECT/)), report
      assert [_] = Enum.filter(qs, &(&1.source == "tenant_txn" and &1.sql == "begin")), report
      {:ok, fresh} = Notes.get_note(user, vault, "p.md")
      assert fresh.content == "T-base"
    end

    # The tick has no version pre-read: a write committing between the room
    # snapshot and the checkpoint's row read must survive, through the
    # union with the row's stored state (and the seq fence after the read).
    test "a write committed between the tick's snapshot and its row read survives", ctx do
      %{user: user, vault: vault, note: note} = ctx

      Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
        settle_ms: 600_000,
        ceiling_ms: 600_000,
        eager_ms: 600_000
      )

      room = start_room(user, vault, note)
      timer = Engram.CheckpointInterleave.timer_of(room)

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "ROOM-")
        end)

      _ = :sys.get_state(room)

      on_exit(Engram.CheckpointInterleave.arm(:after_room_snapshot))
      send(timer, :tick)
      parked = Engram.CheckpointInterleave.await_parked(:after_room_snapshot, timer)

      # Written against the facade ("base"); the room's edit is in its tail.
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "p.md", "content" => "base REST"},
          actor: "api"
        )

      Engram.CheckpointInterleave.release(:after_room_snapshot, parked)
      _ = :sys.get_state(timer)

      {:ok, fresh} = Notes.get_note(user, vault, "p.md")
      assert {:ok, "ROOM-base REST"} = Notes.authoritative_content(user, fresh)
      assert fresh.content == "ROOM-base REST"
    end

    test "still appends a real update after the bind", ctx do
      %{user: user, vault: vault, note: note} = ctx
      room = start_room(user, vault, note)

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "X")
        end)

      _ = :sys.get_state(room)
      assert tail_count(user, note.id) == 1
      assert_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}
    end

    # An old plugin seeds a CRLF disk file into a live room as raw `\r`
    # inserts. The room is the one healer: it strips them in its own update
    # path, as ONE transaction (one tail row, one broadcast).
    test "a live update that inserts CRs is healed by the room in one transaction", ctx do
      %{user: user, vault: vault, note: note} = ctx
      room = start_room(user, vault, note)

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "a\r\nb\rc\r\n")
        end)

      # The heal is the room's next message after the client update.
      _ = :sys.get_state(room)
      _ = :sys.get_state(room)

      assert CrdtBridge.body_of(SharedDoc.get_doc(room)) == "a\nb\nc\nbase"
      assert tail_count(user, note.id) == 2
    end

    test "a live update with no CR mints no heal", ctx do
      %{user: user, vault: vault, note: note} = ctx
      room = start_room(user, vault, note)

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "a\nb")
        end)

      _ = :sys.get_state(room)
      _ = :sys.get_state(room)
      assert tail_count(user, note.id) == 1
    end
  end

  # ── short-lived rooms compact the tail they hold ───────────────────────────

  describe "a room that stops" do
    alias Engram.Notes.{CrdtRegistry, CrdtTransport}

    defp tail_ids(user, note_id) do
      Repo.with_tenant!(user.id, fn ->
        Repo.all(from(l in CrdtUpdateLog, where: l.note_id == ^note_id, select: l.id))
      end)
    end

    defp gone?(note_id, attempts \\ 200) do
      cond do
        is_nil(CrdtRegistry.lookup(note_id)) -> true
        attempts == 0 -> false
        true -> Process.sleep(10) && gone?(note_id, attempts - 1)
      end
    end

    # One room-free write: the room lives as long as the applying task.
    defp idle_update(user, vault, note_id, text) do
      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note_id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      sv = Yex.encode_state_vector!(client)
      CrdtBridge.ingest_plaintext(client, text)
      {:ok, upd} = Yex.encode_state_as_update(client, sv)

      assert {:ok, _} =
               Task.async(fn -> CrdtTransport.apply_update(user, vault, note_id, upd) end)
               |> Task.await(5_000)

      assert gone?(note_id)
    end

    test "prunes every tail row its doc holds", %{user: user, vault: vault, note: note} do
      for i <- 1..3, do: idle_update(user, vault, note.id, "base #{i}")

      assert tail_ids(user, note.id) == []
      {:ok, fresh} = Notes.get_note(user, vault, "p.md")
      assert fresh.content == "base 3"
    end

    test "keeps a row that decrypts but does not apply", ctx do
      %{user: user, vault: vault, note: note} = ctx
      st = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
      _ = CrdtPersistence.update_v1(st, <<255, 254, 253, 0, 1, 2>>, note.id, CrdtBridge.new_doc())
      [garbage] = tail_ids(user, note.id)

      idle_update(user, vault, note.id, "base edited")

      assert tail_ids(user, note.id) == [garbage]
    end

    test "keeps rows it never folded", %{user: user, vault: vault, note: note} do
      # Undecryptable at bind, so not in the doc.
      bad = Engram.Fixtures.opaque_tail_row!(user.id, vault.id, note.id)

      # Appended by another writer while the room is up, so not in the doc.
      {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)
      {:ok, %{state: foreign_upd}} = CrdtBridge.merge_plaintext(nil, "foreign")
      st = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
      _ = CrdtPersistence.update_v1(st, foreign_upd, note.id, CrdtBridge.new_doc())
      [foreign] = tail_ids(user, note.id) -- [bad.id]

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.insert(0, "X")
        end)

      :ok = CrdtTransport.confirm_appended(room)
      ref = Process.monitor(room)
      SharedDoc.unobserve(room)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

      assert Enum.sort(tail_ids(user, note.id)) == Enum.sort([bad.id, foreign])
    end
  end

  describe "strict_doc/4" do
    # One level past the walker's cap: y_ex itself still reads it, so a missing
    # check shows up here without crashing the test node.
    defp too_deep do
      doc = CrdtBridge.new_doc()
      nested = Enum.reduce(1..65, 1, fn _, inner -> [inner] end)
      Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "k", nested)
      {:ok, update} = Yex.encode_state_as_update(doc)
      update
    end

    defp row(bytes, user, note_id) do
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(bytes, user, note_id)
      %CrdtUpdateLog{note_id: note_id, update_ciphertext: ct, update_nonce: nonce}
    end

    test "refuses unsafe bytes in the state and in a tail row before y_ex reads them",
         %{user: user, note: note} do
      assert {:ok, _} = CrdtBridge.doc_from_state(too_deep())

      assert {:error, :unsafe} = CrdtPersistence.strict_doc(too_deep(), user, note.id, [])

      assert {:error, :unsafe} =
               CrdtPersistence.strict_doc(nil, user, note.id, [row(too_deep(), user, note.id)])
    end

    test "applies the state and every row, and tells a row that will not decrypt",
         %{user: user, note: note} do
      doc = CrdtBridge.new_doc()
      Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, "hello")
      {:ok, update} = Yex.encode_state_as_update(doc)

      assert {:ok, empty} = CrdtPersistence.strict_doc(nil, user, note.id, [])
      assert CrdtBridge.body_of(empty) == ""

      for {state, rows} <- [{update, []}, {nil, [row(update, user, note.id)]}] do
        assert {:ok, read} = CrdtPersistence.strict_doc(state, user, note.id, rows)
        assert CrdtBridge.body_of(read) == "hello"
      end

      other = row(update, user, Ecto.UUID.generate())
      assert {:error, :decrypt} = CrdtPersistence.strict_doc(update, user, note.id, [other])
    end
  end
end
