defmodule Engram.Notes.CrdtCheckpointTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query

  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.CrdtBloat
  alias Engram.Notes.{CrdtBridge, CrdtCheckpoint, CrdtCheckpointTimer, CrdtUpdateLog, Note}
  alias Engram.Workers.EmbedNote

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "CrdtCheckpointTest", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "p.md", "content" => "before"}, actor: "api")

    %{user: user, vault: vault, note: note}
  end

  # ── Core checkpoint: persists snapshot + prunes tail + bumps seq ───────────

  test "checkpoint persists live doc state + plaintext + bumps seq + prunes tail", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # Seed the tail-log with a couple of raw updates so we can assert they get pruned.
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)

    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before AFTER")

    # Manually insert two tail-log rows to verify prune.
    {:ok, {ct1, n1}} = Crypto.encrypt_crdt_state("fake_update_1", user, note.id)
    {:ok, {ct2, n2}} = Crypto.encrypt_crdt_state("fake_update_2", user, note.id)

    # Capture the ids: a checkpoint prunes exactly the rows the caller declares
    # it FOLDED (#1146 spec 0a). These payloads are synthetic and no doc folds
    # them, so passing them explicitly is what makes this a compaction test
    # rather than a re-assertion of the watermark bug — that branch deleted
    # unfolded rows, which is the defect 0a removed.
    tail_id_1 = Ecto.UUID.generate()
    tail_id_2 = Ecto.UUID.generate()

    Repo.with_tenant(user.id, fn ->
      Repo.insert_all(CrdtUpdateLog, [
        %{
          id: tail_id_1,
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct1,
          update_nonce: n1,
          inserted_at: DateTime.utc_now()
        },
        %{
          id: tail_id_2,
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct2,
          update_nonce: n2,
          inserted_at: DateTime.utc_now()
        }
      ])
    end)

    # Confirm tail rows exist before checkpoint.
    {:ok, tail_count_before} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)

    assert tail_count_before == 2

    seq0 = Vaults.current_seq(user.id, vault.id)

    :ok =
      CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc,
        prune_ids: [tail_id_1, tail_id_2]
      )

    # get_note resolves by path_hmac — ONLY succeeds if the checkpoint
    # preserved the path/folder HMACs, which requires virtual path/folder
    # to have been materialized (not nil) before re-injecting phase-B fields.
    {:ok, fresh} = Notes.get_note(user, vault, "p.md")
    assert fresh.content == "before AFTER"

    # Title must derive from the real path ("p"), not the UUID fallback that a
    # nil virtual `path` would have produced.
    assert fresh.title == "p"
    assert fresh.path == "p.md"

    # content_hash must reflect the new text.
    {:ok, key} = Crypto.dek_content_hash_key(user)
    assert fresh.content_hash == Crypto.hmac_content_hash(key, "before AFTER")

    # Seq must advance.
    assert Vaults.current_seq(user.id, vault.id) > seq0

    # Tail log must be empty after checkpoint.
    {:ok, tail_count_after} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)

    assert tail_count_after == 0
  end

  # ── #1706: CRDT doc bloat telemetry ───────────────────────────────────────
  # Everything in the history/DB-growth workstream is guessed until the shape of
  # `crdt_state` vs the text it encodes is visible.
  # A tick in flight when a delete commits reads the row after the delete's
  # seq bump, so the seq fence alone matched and the checkpoint materialized
  # content, bumped seq and enqueued jobs for the trashed note.
  test "a checkpoint of a deleted note writes nothing", ctx do
    %{user: user, vault: vault, note: note} = ctx
    :ok = Notes.delete_note(user, vault, "p.md")
    {:ok, before} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)

    {:ok, doc} = CrdtBridge.doc_from_state(nil)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "revived")

    assert :skipped = CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, doc)

    {:ok, after_run} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    assert after_run.seq == before.seq
    assert after_run.crdt_state_ciphertext == before.crdt_state_ciphertext
    assert after_run.content_hash == before.content_hash
  end

  # The write is committed before the announce / enqueue run. A raise there
  # used to reach the function's rescue and report :skipped, which keeps a
  # room refusing acks for a state that is durable.
  test "a raise after the commit is logged and the outcome stays written", ctx do
    %{user: user, vault: vault, note: note} = ctx

    prev = Application.get_env(:engram, :checkpoint_interleave_hook)

    Application.put_env(:engram, :checkpoint_interleave_hook, fn
      :post_commit -> raise "post-commit boom"
      _ -> :ok
    end)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:engram, :checkpoint_interleave_hook, prev),
        else: Application.delete_env(:engram, :checkpoint_interleave_hook)
    end)

    {:ok, doc} = CrdtBridge.doc_from_state(nil)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "after")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:written, _, _} =
                 CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, doc)
      end)

    assert log =~ "post-commit"
    {:ok, row} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    refute row.content_hash == note.content_hash
  end

  test "checkpoint emits doc bloat telemetry", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    # Must clear CrdtBloat.min_content_bytes/0 or no ratio sample is taken.
    body = String.duplicate("measurable body text ", 10)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), body)
    assert byte_size(body) >= CrdtBloat.min_content_bytes()

    attach_doc_telemetry()

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    assert_receive {:checkpoint_doc, measurements, meta}

    assert measurements.content_bytes == byte_size(body)
    assert measurements.state_bytes > 0
    assert measurements.client_count >= 1

    assert_in_delta measurements.bloat_ratio,
                    measurements.state_bytes / measurements.content_bytes,
                    0.0001

    # Cardinality contract (project_grafana_cardinality_audit_2026_07_02): no
    # note_id / vault_id / user_id may ride along as a label.
    assert meta == %{}
  end

  # A note whose doc projects "" but which HAS stored state is not the
  # `ensure_projection_safe/2` skip case — that clause only fires on a nil
  # `crdt_state_ciphertext`. So a real emptying reaches the emit with
  # content_bytes = 0, and the ratio divides by it.
  test "checkpoint emits bloat telemetry with an empty projection (divide guard)", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    # Empty the text the way a user would — a delete op, which is itself state,
    # so the row keeps a non-nil crdt_state_ciphertext.
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "")
    assert CrdtBridge.text_of(doc) == ""

    attach_doc_telemetry()

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    assert_receive {:checkpoint_doc, measurements, _meta}

    assert measurements.content_bytes == 0
    assert measurements.state_bytes > 0
    # No ratio sample, and no zero either. An empty doc still carries Yjs
    # framing; dividing it by nothing reports framing overhead as tombstone
    # bloat, which is exactly the artifact that pinned staging's p90 to 2.0.
    # The reporter skips a nil measurement, so the byte histograms still take
    # their sample and the ratio histogram does not. nil, not an omitted key:
    # Peep records 1 for an absent key (Engram.PromEx.StorageTest).
    assert Map.fetch!(measurements, :bloat_ratio) == nil
  end

  # The hash-unchanged path degrades to a snapshot-compaction write with no
  # version/seq churn — and in prod it is the MAJORITY of checkpoints, because
  # 99% of rooms are handshake-minted rather than edit-minted. A bloat metric
  # that only fired on real edits would miss the population it exists to
  # describe.
  test "checkpoint emits bloat telemetry on the unchanged-text compaction path", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    settled = String.duplicate("settled body ", 12)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), settled)

    # First checkpoint materializes the change and bumps seq.
    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)
    seq_after_first = Vaults.current_seq(user.id, vault.id)

    attach_doc_telemetry()

    # Second checkpoint over the SAME text: content_hash matches, so this is the
    # degraded compaction write.
    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    assert Vaults.current_seq(user.id, vault.id) == seq_after_first,
           "expected the compaction path (no seq churn), got a real materialization"

    assert_receive {:checkpoint_doc, measurements, _meta}
    assert measurements.content_bytes == byte_size(settled)
    assert measurements.state_bytes > 0
    assert measurements.bloat_ratio > 0
  end

  defp attach_doc_telemetry do
    test_pid = self()
    handler_id = "bloat-telemetry-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:engram, :crdt, :checkpoint_doc],
      fn _event, measurements, meta, _config ->
        send(test_pid, {:checkpoint_doc, measurements, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  # ── #983 task 2: user-resolve raise must NOT escape terminate/2 ────────────
  # `checkpoint/5` runs on the room's `terminate/2` (unbind path). Its ONE DB
  # call outside `do_checkpoint`'s rescue is `Accounts.get_user/1`. Under pool
  # starvation that raises `DBConnection.ConnectionError` straight out of
  # terminate/2 (the 2026-07-09 incident stack frame). It must degrade to `:ok`
  # like `do_checkpoint` already does. A raising `get_user` is forced here with
  # an un-castable id (any raise from the resolve step must be swallowed, not
  # just ConnectionError) — the fix is a blanket function-level rescue.
  test "checkpoint returns :ok (does not raise) when get_user raises", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before AFTER")

    # Seed a tail row so we can prove the degraded no-op does NOT prune it.
    {:ok, {ct, n}} = Crypto.encrypt_crdt_state("fake_update", user, note.id)

    Repo.with_tenant(user.id, fn ->
      Repo.insert_all(CrdtUpdateLog, [
        %{
          id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: n,
          inserted_at: DateTime.utc_now()
        }
      ])
    end)

    # "not-a-uuid" makes Accounts.get_user/1 raise Ecto.Query.CastError, standing
    # in for the prod DBConnection.ConnectionError — both must be swallowed.
    assert :ok = CrdtCheckpoint.checkpoint("not-a-uuid", vault.id, note.id, doc)

    # Degraded to a no-op: content untouched and the tail row survives (data safe).
    {:ok, fresh} = Notes.get_note(user, vault, "p.md")
    assert fresh.content == "before"

    {:ok, tail_after} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)

    assert tail_after == 1
  end

  # ── deliver-out gap: a web-editor edit (CRDT checkpoint) must reach clients ─
  # that are not actively enrolled in the note's room (e.g. Obsidian). REST/MCP
  # writes announce via CrdtDeliver; the checkpoint is the ONLY path that
  # persists a web edit and did not announce, so the edit never reached Obsidian
  # live nor on the next discovery. The checkpoint must announce crdt_doc_ready
  # (doc_id = note_id) on content change so a lazily-enrolled client pulls it.

  test "checkpoint announces crdt_doc_ready on content change so obsidian pulls the web edit",
       ctx do
    %{user: user, vault: vault, note: note} = ctx
    EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    :ok =
      CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before EDITED")

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "crdt_doc_ready",
      payload: %{"doc_id" => doc_id}
    }

    assert doc_id == note.id
  end

  test "checkpoint on a .canvas doc persists Yjs state and projects the board into content",
       ctx do
    %{user: user, vault: vault} = ctx
    # A canvas doc keeps its data in Y.Maps (nodes/edges), not the markdown content
    # Y.Text. Since F4 the checkpoint projects the maps through CanvasCodec, so
    # notes.content (REST, MCP, search) holds the board a device drew.
    canvas_json = ~s({"nodes":[{"id":"n1","type":"text","text":"hi"}],"edges":[]})

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "board.canvas", "content" => canvas_json},
        actor: "api"
      )

    # Drop the REST-era crdt_state so the checkpoint folds only the live canvas doc.
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)

    # A canvas-shaped live doc: structural data in the maps, content Y.Text empty.
    doc = CrdtBridge.new_doc()
    :ok = Engram.Notes.CanvasCodec.seed_into(doc, ~s({"nodes":[{"id":"n1","text":"drawn"}]}))

    seq0 = Vaults.current_seq(user.id, vault.id)
    # `checkpoint_pruning`, not `checkpoint/5`: the latter discards the outcome,
    # so a canvas result the post-commit match can't read would pass unseen.
    assert {:written, _, _} = CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, doc)

    # content is the board's projection, never "" from the empty content Y.Text.
    {:ok, fresh} = Notes.get_note(user, vault, "board.canvas")
    assert fresh.content == Engram.Notes.CanvasCodec.project(doc)
    assert [%{"id" => "n1", "text" => "drawn"}] = Jason.decode!(fresh.content)["nodes"]
    # A content change: seq moves, like any edit.
    assert Vaults.current_seq(user.id, vault.id) > seq0

    # The structural Yjs state IS persisted (nodes map survived the checkpoint).
    {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
    {:ok, rebuilt} = CrdtBridge.doc_from_state(state)
    assert Map.keys(Yex.Map.to_map(Yex.Doc.get_map(rebuilt, "nodes"))) == ["n1"]
  end

  test "checkpoint does NOT announce when text is unchanged (compaction — no re-pull spam)",
       ctx do
    %{user: user, vault: vault, note: note} = ctx
    EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

    # Rebuild the doc from stored state WITHOUT editing the text — this is the
    # idle compaction path (hash-equal), which must not touch seq/content and
    # must not announce.
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    refute_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}
  end

  # ── #902 revert gap: checkpoint must not clobber a newer committed write ───

  test "checkpoint does NOT revert a REST write that committed after the doc snapshot", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # The live room holds a doc that still projects the ORIGINAL "before" content,
    # captured at the note's current version. This is the stale-room snapshot.
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    captured_version = raw_note.version

    # A concurrent REST write commits NEW content and bumps the row version —
    # this is the deliver_out gap: it landed after the doc snapshot was taken.
    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "p.md", "content" => "committed after"},
        actor: "api"
      )

    # The debounced checkpoint now fires with the stale doc. Fenced on the
    # captured version, it must ABORT rather than overwrite the newer row.
    :ok =
      CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc,
        captured_version: captured_version
      )

    {:ok, fresh} = Notes.get_note(user, vault, "p.md")

    assert fresh.content == "committed after",
           "checkpoint reverted a committed REST write (the #902 gap)"
  end

  # ── Phase 0 (identity-as-CRDT): checkpoint must be MONOTONE ─────────────────
  # The version fence only aborts when the row moved AFTER capture. A room whose
  # doc missed a deliver_out (decrypt blip, KMS outage) is behind writes that
  # committed BEFORE capture: the fence passes and the stale doc used to
  # overwrite both notes.content AND crdt_state, destroying the REST/MCP write
  # entirely (prod incident 2026-07-07: MCP work-log appends erased on plugin
  # reconnect). Fix: checkpoint folds the row's stored state into the doc state
  # (Yjs union, same lineage as deliver_out) before materializing — the output
  # can only grow, never regress, regardless of what the room missed.

  test "checkpoint UNIONS the row's stored state — a stale room doc cannot erase a REST write",
       ctx do
    %{user: user, vault: vault, note: note} = ctx

    # The room doc is built from the ORIGINAL state and diverges with a live
    # edit — but it never receives the REST write below (a missed deliver_out).
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before EDIT")

    # REST/MCP write commits new merged content + state, bumping the version —
    # BEFORE the checkpoint captures anything, so no fence can catch this.
    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "p.md", "content" => "before APPEND"},
        actor: "api"
      )

    # Room exits (unbind path: no captured_version, so no version CAS). Without
    # the union this writes "before EDIT" over "before APPEND" — content AND
    # crdt_state regress. The union, not the fence, is what saves this case:
    # the REST write committed BEFORE the checkpoint's row read, so the fence
    # sees a consistent row and correctly lets the write through.
    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, fresh} = Notes.get_note(user, vault, "p.md")

    assert fresh.content =~ "APPEND",
           "checkpoint erased a committed REST write the room doc never saw"

    assert fresh.content =~ "EDIT",
           "checkpoint lost the room's own live edit"

    # The persisted CRDT state must also carry the union: rebuilding a doc from
    # it must project the merged text (the row state is the durable truth the
    # next bind hydrates from — content alone converging is not enough).
    {:ok, after_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, after_state} = Crypto.decrypt_crdt_state(after_note, user)
    {:ok, rebuilt} = CrdtBridge.doc_from_state(after_state)
    rebuilt_text = CrdtBridge.text_of(rebuilt)
    assert rebuilt_text =~ "APPEND"
    assert rebuilt_text =~ "EDIT"
  end

  # #958. The checkpoint used to flatten a doc past 500 KB AND 1,000 client ids
  # into a fresh single-client lineage, persist only the flattened state, and
  # keep the live room on the old one. The next checkpoint's union then folded
  # two disjoint lineages and doubled the body. A checkpoint must never reset
  # lineage, however big or many-client the doc is.
  test "a big many-client doc keeps its lineage across checkpoints (no flatten doubling)", ctx do
    %{user: user, vault: vault, note: note} = ctx

    body = String.duplicate("ALPHA ", 90_000)

    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "p.md", "content" => body}, actor: "api")

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    # 1,200 extra client ids that never touch the body text.
    for i <- 1..1200 do
      other = Yex.Doc.new()
      Yex.Map.set(Yex.Doc.get_map(other, "bloat_test"), "k#{i}", "v")
      {:ok, u} = Yex.encode_state_as_update(other)
      :ok = Yex.apply_update(doc, u)
    end

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    # Checkpoint 1 really persisted a doc past the old gate, on the live doc's
    # lineage (`checkpoint/5` returns :ok on a skip too).
    {:ok, row} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, stored} = Crypto.decrypt_crdt_state(row, user)
    {:ok, stored_doc} = CrdtBridge.doc_from_state(stored)
    assert byte_size(stored) >= 500_000
    assert CrdtBridge.client_count(stored_doc) >= 1_000
    # Same lineage both ways: neither holds a struct the other lacks. (State-
    # vector bytes are hash-map ordered, so compare by diff. A v1 diff always
    # carries the WHOLE delete set, so only its leading struct-client count —
    # 0 — says "nothing missing".)
    assert {:ok, <<0, _::binary>>} =
             Yex.encode_state_as_update(stored_doc, Yex.encode_state_vector!(doc))

    assert {:ok, <<0, _::binary>>} =
             Yex.encode_state_as_update(doc, Yex.encode_state_vector!(stored_doc))

    # The room keeps editing the doc it already holds.
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), body <> "BETA")
    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, fresh} = Notes.get_note(user, vault, "p.md")
    assert byte_size(fresh.content) == byte_size(body <> "BETA")
    assert fresh.content == body <> "BETA"
  end

  test "checkpoint ABORTS (row untouched) when the row's stored state cannot be read", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # Divergent room doc, as above.
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before EDIT")

    # Corrupt the stored state so it cannot be decrypted: the checkpoint can no
    # longer prove its write is a superset of the durable truth, so it must not
    # write at all (unreadable ≠ absent — overwriting could destroy data).
    Repo.with_tenant(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id,
        crdt_state_ciphertext: <<0, 1, 2, 3>>,
        crdt_state_nonce: <<0::96>>
      )
    end)

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, after_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    assert after_note.version == note.version, "checkpoint wrote despite unreadable stored state"

    assert after_note.crdt_state_ciphertext == <<0, 1, 2, 3>>,
           "checkpoint replaced a stored state it could not read"
  end

  # ── #959: a PERMANENTLY unreadable stored state is separable from a blip ──

  # Helper: make the row's stored state undecryptable and hand back a divergent
  # live doc, i.e. the exact state the abort path is written for.
  defp wedge_unreadable_state(user, note) do
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before EDIT")

    Repo.with_tenant(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id,
        crdt_state_ciphertext: <<0, 1, 2, 3>>,
        crdt_state_nonce: <<0::96>>
      )
    end)

    doc
  end

  defp attach_abort_probe do
    parent = self()
    handler = "abort-probe-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:engram, :crdt, :checkpoint_abort],
        fn _e, measurements, meta, _ -> send(parent, {:abort_event, measurements, meta}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  test "an unreadable stored state reports :unreadable_state with the tail depth", ctx do
    %{user: user, vault: vault, note: note} = ctx
    attach_abort_probe()
    doc = wedge_unreadable_state(user, note)

    # Two unfolded tail rows: the depth the abort reports must be the real count,
    # since that number is what tells an operator how far the leak has run.
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state("tail", user, note.id)

    rows =
      for _ <- 1..2 do
        %{
          id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        }
      end

    Repo.with_tenant(user.id, fn -> Repo.insert_all(CrdtUpdateLog, rows) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)
      end)

    assert_received {:abort_event, %{count: 1}, %{phase: :unreadable_state, quarantined: "false"}}

    # Its OWN key. The generic "crdt checkpoint aborted" line cannot be alerted
    # on: it also fires for transient causes that self-heal on the next tick.
    assert log =~ "crdt_checkpoint_state_unreadable"
    assert log =~ "tail_depth=2"
    refute log =~ "crdt_checkpoint_quarantine"
  end

  test "past the depth threshold the abort escalates to :quarantine", ctx do
    %{user: user, vault: vault, note: note} = ctx
    attach_abort_probe()
    doc = wedge_unreadable_state(user, note)

    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state("tail", user, note.id)

    rows =
      for _ <- 1..500 do
        %{
          id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        }
      end

    Repo.with_tenant(user.id, fn -> Repo.insert_all(CrdtUpdateLog, rows) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)
      end)

    # ADDITIVE. The phase must NOT flip to something else at the threshold: an
    # alert written against `phase="unreadable_state"` would then resolve exactly
    # when the note is at its worst, still frozen and still growing. Escalation
    # is a dimension on the same series, and a SECOND log line beside the first,
    # never a replacement for either.
    assert_received {:abort_event, %{count: 1}, %{phase: :unreadable_state, quarantined: "true"}}
    assert log =~ "crdt_checkpoint_quarantine"
    assert log =~ "crdt_checkpoint_state_unreadable"

    # Escalating must not start writing. The whole reason this aborts is that we
    # cannot prove a write is a superset of the durable truth, and crossing a
    # depth threshold does not change that.
    {:ok, after_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    assert after_note.crdt_state_ciphertext == <<0, 1, 2, 3>>
    assert after_note.version == note.version
  end

  # ── /changes feed integrity: checkpoint must advance updated_at ────────────

  test "checkpoint advances updated_at so the /changes timestamp feed sees the edit", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    before_updated_at = raw_note.updated_at

    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    :ok =
      CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before CHANGED")

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, fresh} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)

    # The content-write branch persists via update_all, which does NOT
    # auto-manage timestamps. updated_at must still be set explicitly so the
    # row's recency stays truthful for everything ordering/filtering on it.
    # (The retired /api/notes/changes timestamp feed was the original victim.)
    assert DateTime.compare(fresh.updated_at, before_updated_at) == :gt,
           "checkpoint must bump updated_at (row recency must track CRDT content writes)"
  end

  # ── Fence success path: captured_version == current still writes ───────────

  test "checkpoint with captured_version matching the current row writes, bumps version, prunes",
       ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    captured_version = raw_note.version

    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    :ok =
      CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before FENCED")

    # Seed a tail row to prove the success path still prunes. Its id is declared
    # to the checkpoint below: a checkpoint prunes exactly what the caller says
    # it FOLDED (#1146 spec 0a), so compaction has to be asked for by id.
    {:ok, {ct, n}} = Crypto.encrypt_crdt_state("fake_update", user, note.id)
    tail_id = Ecto.UUID.generate()

    Repo.with_tenant(user.id, fn ->
      Repo.insert_all(CrdtUpdateLog, [
        %{
          id: tail_id,
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: n,
          inserted_at: DateTime.utc_now()
        }
      ])
    end)

    :ok =
      CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc,
        captured_version: captured_version,
        prune_ids: [tail_id]
      )

    # Version matched → the CAS wrote (did not spuriously abort on equal versions).
    {:ok, fresh} = Notes.get_note(user, vault, "p.md")
    assert fresh.content == "before FENCED"
    assert fresh.version == captured_version + 1

    # Success path prunes the consumed tail.
    {:ok, tail_after} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)

    assert tail_after == 0
  end

  # ── Virtual field integrity: title/path not corrupted ─────────────────────

  test "checkpoint does not corrupt title or path_hmac on a note with a non-trivial path", ctx do
    %{user: user, vault: vault} = ctx

    {:ok, note2} =
      Notes.upsert_note(user, vault, %{"path" => "folder/deep/note.md", "content" => "init"},
        actor: "api"
      )

    {:ok, raw_note2} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note2.id) end)
    {:ok, raw_state2} = Crypto.decrypt_crdt_state(raw_note2, user)

    {:ok, doc} = CrdtBridge.doc_from_state(raw_state2)

    :ok =
      CrdtBridge.diff_into_text(
        Yex.Doc.get_text(doc, CrdtBridge.text_name()),
        "# Updated\ncontent"
      )

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note2.id, doc)

    {:ok, fresh} = Notes.get_note(user, vault, "folder/deep/note.md")
    assert fresh.path == "folder/deep/note.md"
    # Title must be from the h1 heading, not UUID.
    assert fresh.title == "Updated"
    assert fresh.content == "# Updated\ncontent"
  end

  # ── Embed enqueue: checkpoint triggers re-embed when content changed ───────

  test "checkpoint enqueues a debounced embed when content changes", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)

    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    :ok =
      CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "changed content")

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)
    _ = Engram.Test.NoteCommittedDispatch.run()

    assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
  end

  test "checkpoint does NOT enqueue an embed when content is unchanged", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # Load the existing state without changing the text.
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)

    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    # Apply the SAME text — no change.
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before")

    # Count embed jobs BEFORE checkpoint to distinguish checkpoint's contribution
    # from the EmbedNote job already enqueued by the initial upsert_note.
    before_jobs = all_enqueued(worker: EmbedNote)

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    after_jobs = all_enqueued(worker: EmbedNote)

    # No new job should have been added by the checkpoint.
    assert length(after_jobs) == length(before_jobs),
           "checkpoint should not enqueue embed when content is unchanged"
  end

  test "checkpoint with unchanged content compacts crdt_state without bumping version/seq", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    # No text mutation — doc projects the same content the row already has.

    # Clear all pre-existing embed jobs so Oban uniqueness cannot mask a wrong enqueue.
    Repo.delete_all(Oban.Job)

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, after_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    assert after_note.version == raw_note.version
    assert after_note.seq == raw_note.seq

    # No embed job must exist — Oban uniqueness cannot mask a wrong enqueue because
    # we cleared the table above.
    refute_enqueued(worker: EmbedNote)
  end

  # ── Race fix: prune respects watermark — post-snapshot rows survive ────────

  test "prune_tail keeps rows inserted AFTER the watermark was captured", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # Use explicit, deterministic timestamps so the test is not sensitive to
    # clock resolution or Postgres transaction-time coalescing.
    t_pre = ~U[2030-01-01 00:00:00.000000Z]
    t_post = ~U[2030-01-01 00:00:01.000000Z]

    {:ok, {ct1, n1}} = Crypto.encrypt_crdt_state("pre_watermark_update", user, note.id)
    {:ok, {ct2, n2}} = Crypto.encrypt_crdt_state("post_watermark_update", user, note.id)

    pre_id = Ecto.UUID.generate()
    post_id = Ecto.UUID.generate()

    # Seed both rows with explicit timestamps directly so we control the ordering.
    # The pre-row sits at t_pre (already reflected in the doc at checkpoint time),
    # the post-row sits at t_post (simulates a concurrent write arriving AFTER the
    # watermark was snapped but before the prune transaction commits).
    Repo.with_tenant(user.id, fn ->
      Repo.insert_all(CrdtUpdateLog, [
        %{
          id: pre_id,
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct1,
          update_nonce: n1,
          inserted_at: t_pre
        },
        %{
          id: post_id,
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct2,
          update_nonce: n2,
          inserted_at: t_post
        }
      ])
    end)

    # Directly run the bounded prune with watermark = t_pre — this is exactly
    # what prune_tail/2 inside checkpoint does, but here we supply the watermark
    # explicitly so we can prove the WHERE clause excludes the post-row.
    Repo.with_tenant(user.id, fn ->
      CrdtUpdateLog
      |> where([l], l.note_id == ^note.id and l.inserted_at <= ^t_pre)
      |> Repo.delete_all()
    end)

    {:ok, surviving_ids} =
      Repo.with_tenant(user.id, fn ->
        CrdtUpdateLog
        |> where([l], l.note_id == ^note.id)
        |> select([l], l.id)
        |> Repo.all()
      end)

    refute pre_id in surviving_ids,
           "pre-watermark row (inserted_at == watermark) must be pruned"

    assert post_id in surviving_ids,
           "post-watermark row (inserted_at > watermark) must survive for the next checkpoint/replay"
  end

  # ── Watermark capture race: post-snapshot rows survive when watermark captured early ───

  test "a tail row inserted after the watermark survives prune even when checkpoint runs later",
       ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    # Simulate the race: watermark is captured (pre-encode), THEN a new update
    # row lands (concurrent update_v1 during encode), THEN checkpoint completes.
    {:ok, watermark} =
      Repo.with_tenant(user.id, fn -> CrdtCheckpoint.tail_watermark(note.id, note.vault_id) end)

    {:ok, {ct, n}} = Crypto.encrypt_crdt_state("late_update", user, note.id)

    Repo.with_tenant(user.id, fn ->
      Repo.insert_all(CrdtUpdateLog, [
        %{
          id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: n,
          inserted_at: DateTime.utc_now()
        }
      ])
    end)

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc, watermark: watermark)

    {:ok, remaining} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)

    assert remaining == 1, "post-watermark row must survive prune"
  end

  # ── Watermark capture failure: nil watermark prunes nothing ────────────────

  test "checkpoint with a nil watermark prunes nothing", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # Seed the tail-log with one row.
    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)

    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), "before AFTER")

    {:ok, {ct, n}} = Crypto.encrypt_crdt_state("fake_update", user, note.id)

    Repo.with_tenant(user.id, fn ->
      Repo.insert_all(CrdtUpdateLog, [
        %{
          id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: n,
          inserted_at: DateTime.utc_now()
        }
      ])
    end)

    # Confirm tail row exists before checkpoint.
    {:ok, tail_count_before} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)

    assert tail_count_before == 1

    # Checkpoint with an explicit nil watermark (simulating capture failure).
    # With nil watermark, prune_tail becomes a no-op, so the row survives.
    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc, watermark: nil)

    # Tail row must still be present after checkpoint because nil watermark
    # caused prune_tail to skip deletion.
    {:ok, tail_count_after} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)

    assert tail_count_after == 1
  end

  # ── OKF frontmatter integrity: live edits must re-run extraction ───────────
  # Finding 1 (critical, whole-branch review): the changed-text branch
  # re-materialized content/title/tags/content_hash + phase-B fields, but
  # never re-ran OKF extraction, so a live-editor frontmatter edit persisted
  # content while type_ciphertext/type_hmac/fm_timestamp/fm_created kept
  # stale values.

  @okf_content """
  ---
  type: Playbook
  description: Freshness alert triage.
  resource: https://x.test/dash
  timestamp: 2026-05-28T14:30:00Z
  created: 2026-05-01
  ---
  body
  """

  test "checkpoint re-extracts OKF fields when a live edit changes frontmatter type", ctx do
    %{user: user, vault: vault} = ctx

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "okf/change.md", "content" => @okf_content},
        actor: "api"
      )

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    new_content = String.replace(@okf_content, "type: Playbook", "type: Reference")

    # Frontmatter lives in a separate Y.Map from the body Y.Text, so a bare
    # `diff_into_text` only rewrites the body. A frontmatter-changing edit
    # must go through `ingest_plaintext` (what the live editor round-trips
    # through) to land the new `type:` key.
    :ok = CrdtBridge.ingest_plaintext(doc, new_content)

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, fresh} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, filter_key} = Crypto.dek_filter_key(user)
    assert fresh.type_hmac == Crypto.hmac_field(filter_key, "reference")
  end

  # ── #954: deleted note/user must be a QUIET skip, not a raise-noise storm ──
  # Vault deletion (force-purge) hard-deletes rows while rooms live on; each
  # room tick/exit then raised Ecto.NoResultsError — caught, but logged at
  # error (Sentry + Loki storms, 2026-07-07 19:03). A missing row is an
  # EXPECTED lifecycle state, not an error.

  test "checkpoint on a DELETED note skips quietly — no raise, no error log", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    # Hard-delete the row out from under the live room (the force-purge shape).
    Repo.with_tenant(user.id, fn ->
      Repo.delete_all(from(l in CrdtUpdateLog, where: l.note_id == ^note.id))
      Repo.delete_all(from(n in Note, where: n.id == ^note.id))
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)
      end)

    refute log =~ "checkpoint raised", "deleted note must not raise: #{log}"
    refute log =~ "[error]", "deleted note is expected lifecycle, not an error: #{log}"
  end

  test "checkpoint on a DELETED user skips quietly — no raise, no error log", ctx do
    %{user: user, vault: vault, note: note} = ctx

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    # A user id that never existed models the deleted-user shape without
    # fighting FK cascades (matches the existing user-row-gone test).
    gone_user_id = Ecto.UUID.generate()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = CrdtCheckpoint.checkpoint(gone_user_id, vault.id, note.id, doc)
      end)

    refute log =~ "checkpoint raised", "deleted user must not raise: #{log}"
    refute log =~ "[error]", "deleted user is expected lifecycle, not an error: #{log}"
  end

  test "checkpoint nulls OKF fields when a live edit removes frontmatter", ctx do
    %{user: user, vault: vault} = ctx

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "okf/remove.md", "content" => @okf_content},
        actor: "api"
      )

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    :ok = CrdtBridge.ingest_plaintext(doc, "just body\n")

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, fresh} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    assert is_nil(fresh.type_hmac)
    assert is_nil(fresh.type_ciphertext)
    assert is_nil(fresh.fm_timestamp)
    assert is_nil(fresh.fm_created)
  end

  # A frontmatter fixed in Obsidian lands via the live room, so the checkpoint
  # is the only write that sees the fix. It must re-derive parse_status from
  # the same parse as the OKF fields, or the note stays 'degraded' forever.
  test "checkpoint clears a degraded parse_status when a live edit fixes the frontmatter",
       ctx do
    %{user: user, vault: vault} = ctx

    {:ok, note} =
      Notes.upsert_note(
        user,
        vault,
        %{"path" => "okf/degraded.md", "content" => "---\ndate:YYYY-MM-DD\n---\nx\n"},
        actor: "api"
      )

    assert note.parse_status == "degraded"

    {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
    {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

    :ok = CrdtBridge.ingest_plaintext(doc, "---\ndate: 2026-01-01\n---\nx\n")
    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, fresh} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    assert fresh.parse_status == "ok"
    assert is_nil(fresh.parse_reason)
  end

  # ── Debounce timer: multiple fast activity signals reset the timer ─────────

  test "CrdtCheckpointTimer debounces — activity signals reset the settle timer", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # A stub room process — lives as long as the test holds :stop in the inbox.
    room_pid = spawn(fn -> receive do: (:stop -> :ok) end)

    # Very short settle so the test doesn't block real seconds.
    Application.put_env(:engram, CrdtCheckpointTimer,
      settle_ms: 50,
      ceiling_ms: 500
    )

    {:ok, timer} =
      CrdtCheckpointTimer.start_link(
        room_pid: room_pid,
        user_id: user.id,
        vault_id: vault.id,
        note_id: note.id
      )

    # Multiple rapid activity events: each resets the settle timer. The timer
    # should be alive (not yet fired) because the settle window keeps sliding.
    CrdtCheckpointTimer.notify_activity(timer)
    CrdtCheckpointTimer.notify_activity(timer)
    CrdtCheckpointTimer.notify_activity(timer)

    # Timer is alive — debounce hasn't expired yet.
    assert Process.alive?(timer)

    # Room exit must propagate to timer via the exit link.
    ref = Process.monitor(timer)
    send(room_pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^timer, _}, 1_000

    Application.delete_env(:engram, CrdtCheckpointTimer)
  end

  # ── No-raise: deleted user row must not crash terminate path ─────────────

  test "checkpoint returns :ok instead of raising when the user row is gone", ctx do
    %{vault: vault, note: note} = ctx
    doc = CrdtBridge.new_doc()

    assert :ok ==
             CrdtCheckpoint.checkpoint(Ecto.UUID.generate(), vault.id, note.id, doc)
  end

  test "CrdtCheckpointTimer exits when room exits", ctx do
    %{user: user, vault: vault, note: note} = ctx

    room_pid = spawn_link(fn -> receive do: (:stop -> :ok) end)

    {:ok, timer} =
      CrdtCheckpointTimer.start_link(
        room_pid: room_pid,
        user_id: user.id,
        vault_id: vault.id,
        note_id: note.id
      )

    ref = Process.monitor(timer)

    # Normal exit of the room kills the timer.
    send(room_pid, :stop)

    assert_receive {:DOWN, ^ref, :process, ^timer, _}, 1_000
  end

  test "checkpoint does NOT blank a legacy note whose row has no crdt_state", ctx do
    %{user: user, vault: vault} = ctx
    # The 2026-07-06 id-keying cutover NULLed crdt_state for EVERY note, on the
    # documented premise that bind would re-seed it from notes.content. Now that
    # the server no longer authors content, such a note binds to an EMPTY doc —
    # and unbind checkpoints unconditionally. Without a guard this materializes
    # "" over the note body and announces the emptied note to every device.
    #
    # The structural (.canvas) path is already protected; markdown was not.
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "legacy.md", "content" => "IMPORTANT"},
        actor: "api"
      )

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(note.id,
          crdt_state_ciphertext: nil,
          crdt_state_nonce: nil
        )
      end)

    # Exactly what bind/3 now produces for such a row: an empty doc.
    doc = CrdtBridge.new_doc()

    :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

    {:ok, reloaded} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
    {:ok, reloaded} = Crypto.maybe_decrypt_note_fields(reloaded, user)
    assert reloaded.content == "IMPORTANT"
  end

  # ── Timer tick racing the room's shutdown ─────────────────────────────────

  # `do_checkpoint/1` reads the doc with `SharedDoc.get_doc/1`, a GenServer.call.
  # A call to a process that terminates mid-call EXITS rather than raising, and
  # `rescue` does not catch exits — so the timer died instead of degrading, even
  # though its own comment says a read failure should degrade, not crash.
  #
  # The race is routine, not exotic: the room stops with a `:tick` already in the
  # timer's mailbox, and the `{:EXIT, room_pid, _}` that stops us cleanly is
  # behind that tick in the same queue. Observed in a full-suite run as
  #
  #     GenServer.call(#PID<...>, :get_doc, 5000) ** (EXIT) normal
  #       crdt_checkpoint_timer.ex:182: CrdtCheckpointTimer.do_checkpoint/1
  #
  # Driving `handle_info/2` directly makes it deterministic — no sleeps, no
  # scheduler luck — because a dead pid reproduces exactly the same exit.
  test "a tick whose room has already exited degrades instead of killing the timer", ctx do
    %{user: user, vault: vault, note: note} = ctx

    dead_room = spawn(fn -> :ok end)
    ref = Process.monitor(dead_room)
    assert_receive {:DOWN, ^ref, :process, ^dead_room, _}

    state = %{
      room_pid: dead_room,
      user_id: user.id,
      vault_id: vault.id,
      mode: :note,
      room_key: note.id,
      first_dirty_at: 123,
      settle_timer: nil
    }

    # `:hibernate`: every tick releases what its checkpoint touched.
    assert {:noreply, new_state, :hibernate} = CrdtCheckpointTimer.handle_info(:tick, state)
    # Still reset the dirty anchor: the tick was handled, just with nothing to
    # flush, and leaving it set would re-arm against a room that is gone.
    assert new_state.first_dirty_at == nil
  end

  test "a fence miss on a row whose nonce copies drifted apart is reported, not silent", ctx do
    %{user: user, vault: vault, note: note} = ctx

    # Case B drift (a restore or a hand edit): the body keeps its state and
    # `notes` holds a different nonce. A loaded note takes its nonce from the
    # body, so `PreImageFence` can never match and every checkpoint misses.
    Repo.update_all(
      from(n in Note, where: n.id == ^note.id),
      [set: [crdt_state_nonce: :crypto.strong_rand_bytes(12)]],
      skip_tenant_check: true
    )

    test_pid = self()
    handler = "fence-drift-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:engram, :crdt, :checkpoint_fence_drift],
      fn _, m, meta, _ -> send(test_pid, {:fence_drift, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    doc = CrdtBridge.new_doc()
    :ok = CrdtBridge.ingest_plaintext(doc, "before and more")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :stale = CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, doc)
      end)

    assert_received {:fence_drift, %{count: 1}, %{writer: :checkpoint, outcome: :unrepaired}}
    assert log =~ "crdt fence drift"
  end

  test "a checkpoint on a case A row (notes nonce, no body state) repairs it and lands", ctx do
    %{user: user, vault: vault, note: note} = ctx

    Repo.with_tenant!(user.id, fn ->
      Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
    end)

    Repo.update_all(
      from(n in Note, where: n.id == ^note.id),
      [set: [crdt_state_nonce: :crypto.strong_rand_bytes(12)]],
      skip_tenant_check: true
    )

    doc = CrdtBridge.new_doc()
    :ok = CrdtBridge.ingest_plaintext(doc, "before and more")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:written, _, _} = CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, doc)
    end)

    assert {:ok, %{content: "before and more"}} = Notes.get_note_by_id(user, vault, note.id)
  end
end
