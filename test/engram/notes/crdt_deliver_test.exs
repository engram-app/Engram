defmodule Engram.Notes.CrdtDeliverTest do
  # async: false — registers rooms under :global (cluster-wide names) and
  # subscribes to Endpoint topics. Uses a BARE SharedDoc with no persistence
  # module, so there is no terminate-time DB flush (the :global-room sandbox
  # hazard documented in crdt_channel_test.exs is specifically CrdtPersistence's
  # unbind; a no-op room avoids it).
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.{Notes, Repo}
  alias Engram.Notes.{CrdtBridge, CrdtDeliver, CrdtRegistry, Note}
  alias Yex.Sync.SharedDoc

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "DeliverTest", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  describe "deliver_out/5 — announce" do
    test "broadcasts crdt_doc_ready to the vault crdt topic", %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")
      note_id = Ecto.UUID.generate()

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "a.md", note_id, "# A")

      # The announce carries the note's PATH so a receiver that has never seen
      # this id (e.g. an empty genesis note with no Y.Doc ops to fan out) can
      # materialize the file live instead of waiting for the ~30s pull.
      assert_receive %Phoenix.Socket.Broadcast{
        event: "crdt_doc_ready",
        payload: %{"doc_id" => doc_id, "path" => "a.md"}
      }

      assert doc_id == note_id
    end

    test "announces even when no room is live (no crash, nested path content-type check)",
         %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")
      note_id = Ecto.UUID.generate()

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "deep/nest/b.md", note_id, "x")

      assert_receive %Phoenix.Socket.Broadcast{
        event: "crdt_doc_ready",
        payload: %{"doc_id" => doc_id}
      }

      assert doc_id == note_id
    end
  end

  describe "deliver_out — vault-channel fan-out (idle first-delivery)" do
    test "a REST write broadcasts note_yjs_update carrying the committed state on the sync topic",
         %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "fan.md",
            "content" => "# Fan\n\nfanout body"
          },
          actor: "api"
        )

      # note_changed fires first (maps + confirms the id on the client); the
      # fan-out note_yjs_update follows on the SAME topic (ordered), carrying the
      # full committed Yjs state so an idle device converges room-free.
      assert_receive %Phoenix.Socket.Broadcast{event: "note_changed"}

      assert_receive %Phoenix.Socket.Broadcast{
        event: "note_yjs_update",
        payload: %{"note_id" => note_id, "b64" => b64, "seq" => seq}
      }

      assert note_id == note.id
      # gap-heal (Phase D2): the fan-out carries the note's vault-global
      # change seq (the same value list_changes_by_seq orders by) so a
      # client can detect a missed/reordered live op and self-heal.
      assert seq == note.seq
      state = Base.decode64!(b64)
      assert byte_size(state) > 0
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      text = doc |> Yex.Doc.get_text(CrdtBridge.text_name()) |> Yex.Text.to_string()
      assert text =~ "fanout body"
    end

    # A canvas is delivered since F4 (projectable); other types are not.
    test "does NOT fan out for a non-projectable note", %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      note_id = Ecto.UUID.generate()

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "data.txt", note_id, "x")

      refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 100
    end

    test "a state-less (legacy/lazy) row does NOT fan out note_yjs_update but still announces",
         %{user: user, vault: vault} do
      # load_merged_state returns {:ok, nil} for a row with no persisted CRDT
      # state; the `with {:ok, state} when is_binary(state)` guard skips the
      # broadcast (nothing to fan out), and the announce still lets enrolled
      # clients re-pull. Locks the "never crash / graceful skip" fallback.
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "leg.md", "content" => "x"}, actor: "api")

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Engram.Fixtures.write_note_body!(note.id,
            crdt_state_ciphertext: nil,
            crdt_state_nonce: nil
          )
        end)

      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "leg.md", note.id, "x")

      refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 200
      assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}, 1000
    end

    test "a doc_from_state failure still broadcasts the state with head: nil (no raise)",
         %{user: user, vault: vault} do
      # Deep-corruption fallback: load_merged_state returns a binary that
      # doc_from_state cannot parse (a shouldn't-happen state). fanout_idle must
      # not raise the caller — it broadcasts the state with head: nil, and the
      # client, unable to advance its watermark, re-pulls via coldReceive.
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "g.md", "content" => "x"}, actor: "api")

      {:ok, {ct, nonce}} = Engram.Crypto.encrypt_crdt_state("not a yjs update", user, note.id)

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Engram.Fixtures.write_note_body!(note.id,
            crdt_state_ciphertext: ct,
            crdt_state_nonce: nonce
          )
        end)

      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "g.md", note.id, "x")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "note_yjs_update",
                       payload: %{"note_id" => note_id, "head" => head}
                     },
                     1000

      assert note_id == note.id
      assert head == nil
    end
  end

  describe "fanout_idle/3 — caller already holds the row" do
    test "emits the row's committed state and seq, like the id form",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "row.md", "content" => "body"}, actor: "api")

      {:ok, row} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
      {:ok, state} = Engram.Crypto.decrypt_crdt_state(row, user)
      assert is_binary(state)

      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      assert :ok = CrdtDeliver.fanout_idle(user, vault.id, row)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "note_yjs_update",
                       payload: %{"note_id" => note_id, "b64" => b64, "seq" => seq}
                     },
                     1000

      assert {note_id, seq} == {row.id, row.seq}
      assert Base.decode64!(b64) == state
    end

    test "a state-less row skips quietly", %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      row = %Note{id: Ecto.UUID.generate(), seq: 1, crdt_state_ciphertext: nil}

      assert :ok = CrdtDeliver.fanout_idle(user, vault.id, row)
      refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 200
    end

    test "an undecryptable row logs and skips, never raises", %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      row = %Note{
        id: Ecto.UUID.generate(),
        seq: 1,
        crdt_state_ciphertext: :crypto.strong_rand_bytes(48),
        crdt_state_nonce: :crypto.strong_rand_bytes(12)
      }

      log = capture_log(fn -> assert :ok = CrdtDeliver.fanout_idle(user, vault.id, row) end)
      assert log =~ "crdt deliver state load failed"
      refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 200
    end
  end

  describe "announce_ready/4 — discovery-only (checkpoint path)" do
    test "announces crdt_doc_ready for a .md note without touching any room",
         %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")
      note_id = Ecto.UUID.generate()

      assert :ok = CrdtDeliver.announce_ready(user.id, vault.id, "a.md", note_id)

      assert_receive %Phoenix.Socket.Broadcast{
        event: "crdt_doc_ready",
        payload: %{"doc_id" => ^note_id, "path" => "a.md"}
      }
    end

    test "does NOT announce for a non-projectable note", %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")
      note_id = Ecto.UUID.generate()

      assert :ok = CrdtDeliver.announce_ready(user.id, vault.id, "data.txt", note_id)

      refute_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}
    end
  end

  describe "deliver_out/5 — live-room frame push" do
    # These are PRIMARY-path tests: a real note row exists and deliver-out
    # applies its stored merge-lineage state. Rooms start EMPTY (production
    # rooms bind FROM the snapshot, so a plaintext-seeded bare room would put
    # the same text on a second lineage and double on the state apply).
    test "pushes a yjs frame to a live room's observers", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "n.md", "content" => "base"}, actor: "api")

      room = start_bare_room(note.id, "")
      SharedDoc.observe(room)

      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "n.md", note.id, "base")

      # The observing test process receives the frame produced by applying the
      # stored merge state onto the room's owned doc (deliver-out, gap 3).
      assert_receive {:yjs, frame, ^room}, 1000
      assert is_binary(frame)

      # And the discovery announce still fires for vault clients lacking the room.
      assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}, 1000

      # The room's owned text converged to the stored content.
      doc = SharedDoc.get_doc(room)
      assert CrdtBridge.text_of(doc) == "base"
    end

    test "delivering a frontmatter change updates the live room's Y.Map, not just the body",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "n.md",
            "content" => "---\ntitle: Hi\n---\nnew body\n"
          },
          actor: "api"
        )

      room = start_bare_room(note.id, "")

      :ok =
        CrdtDeliver.deliver_out(
          user.id,
          vault.id,
          "n.md",
          note.id,
          "---\ntitle: Hi\n---\nnew body\n"
        )

      doc = SharedDoc.get_doc(room)
      assert CrdtBridge.frontmatter_of(doc) == {["title"], %{"title" => "\"Hi\""}}
      assert CrdtBridge.body_of(doc) == "new body\n"
    end

    test "re-delivery of already-applied state is a no-op (still announces)",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "n.md", "content" => "same"}, actor: "api")

      room = start_bare_room(note.id, "")
      SharedDoc.observe(room)
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

      # First delivery converges the empty room onto the stored state.
      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "n.md", note.id, "same")
      assert_receive {:yjs, _frame, ^room}, 1000

      # Second delivery of the SAME state: apply_update is idempotent on
      # already-present ops → no new frame broadcast...
      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "n.md", note.id, "same")
      refute_receive {:yjs, _frame, ^room}, 200
      # ...but the announce always fires (twice total).
      assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}, 1000
      assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}, 1000
    end

    test "STILL fans out full state even when a live room exists (first-delivery coverage)",
         %{user: user, vault: vault} do
      # fanout_idle is NOT gated off when a room exists: update_v1 only ships a
      # DELTA, which converges a device that already holds the note, whereas the
      # full-state fan-out is the only thing that makes a NEVER-SEEN device
      # history-full. Suppressing it left first-delivery devices history-less and
      # a concurrent edit resolved to keep-both instead of a clean merge (e2e
      # test_concurrent_edits_both_survive). The double-delivery for a device that
      # has both is an idempotent Yjs re-apply.
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "r.md", "content" => "body"}, actor: "api")

      _room = start_bare_room(note.id, "")

      # Subscribe AFTER upsert so only this direct deliver_out (with a live room)
      # is measured.
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "r.md", note.id, "body")

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "note_yjs_update",
                       payload: %{"note_id" => note_id}
                     },
                     1000

      assert note_id == note.id
    end
  end

  describe "upsert_note wiring" do
    test "an upsert announces crdt_doc_ready (CRDT is the only sync path)",
         %{user: user, vault: vault} do
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

      {:ok, note} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "w.md",
            "content" => "hi",
            "mtime" => 1.0
          },
          actor: "api"
        )

      assert_receive %Phoenix.Socket.Broadcast{
        event: "crdt_doc_ready",
        payload: %{"doc_id" => doc_id}
      }

      assert doc_id == note.id
    end
  end

  # A SharedDoc with NO persistence module (no bind/unbind), registered under the
  # same :global name CrdtRegistry uses, so CrdtRegistry.lookup/1 finds it.
  # auto_exit: false keeps it alive across observer churn within the test.
  # ---------------------------------------------------------------------------
  # State-load failure handling (post-merge review findings)
  #
  # A note that HAS CRDT state which fails to load (decrypt error, KMS outage)
  # must NOT degrade to the plaintext re-diff: re-encoding server-known content
  # on the room's lineage is the doubling corruption this module exists to
  # prevent. The push is skipped (loudly) and the announce still fires so
  # enrolled clients re-pull. Only a row with NO state at all (legacy/lazy
  # rows) may plaintext-ingest — there is no competing lineage to double.
  # ---------------------------------------------------------------------------

  describe "deliver_out/5 — state-load failure handling" do
    test "decrypt failure QUARANTINES the room (killed, no unbind) and still announces",
         %{user: user, vault: vault} do
      # Semantic flip from "skip the push, leave the room alive": a room we
      # could not converge is a poisoned cache — it serves its stale doc to
      # every client the announce triggers to re-pull, blocking delivery of
      # the committed write, and (pre Phase-0 union) its next checkpoint
      # reverted the row. Kill it brutally (no unbind checkpoint — never
      # persist a doc we could not converge); the next join re-binds a fresh
      # room hydrated from the row, which holds the merged truth.
      # The bare room is start_link'ed to this test process; the quarantine
      # kill would propagate over the link, so trap exits.
      Process.flag(:trap_exit, true)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "s.md", "content" => "orig"}, actor: "api")

      # Corrupt the stored CRDT state so decrypt fails (ciphertext mismatch).
      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: <<0, 1, 2, 3>>)
        end)

      room = start_bare_room(note.id, "orig")
      ref = Process.monitor(room)
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

      log =
        capture_log(fn ->
          assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "s.md", note.id, "orig updated")
          assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}, 1000
        end)

      # The poisoned room must be gone — killed, not gracefully stopped
      # (a graceful stop would run unbind → checkpoint of the stale doc).
      assert_receive {:DOWN, ^ref, :process, ^room, :killed}, 1000
      assert CrdtRegistry.lookup(note.id) == nil

      # The degradation is loud (Sentry captures Logger.error).
      assert log =~ "crdt deliver state load failed"
    end

    # y_ex >= 0.13 returns a raise inside the room from update_doc instead of
    # crashing the room. A room that raised mid-apply may hold a partial state
    # it never converged to, so it is quarantined exactly like a failed apply.
    test "an apply that raises inside the room QUARANTINES the room",
         %{user: user, vault: vault} do
      Process.flag(:trap_exit, true)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "r.md", "content" => "orig"}, actor: "api")

      room = start_bare_room(note.id, "")
      ref = Process.monitor(room)
      :sys.replace_state(room, &%{&1 | doc: :not_a_doc})

      capture_log(fn ->
        assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "r.md", note.id, "orig")
      end)

      assert_receive {:DOWN, ^ref, :process, ^room, :killed}, 1000
      assert CrdtRegistry.lookup(note.id) == nil
    end

    test "a STALE apply-failed message in the caller's mailbox does not quarantine a healthy room (#953-review F4)",
         %{user: user, vault: vault} do
      # A timed-out update_doc call can deliver its failure signal AFTER the
      # receive returned, leaving it in this (long-lived, e.g. channel)
      # process's mailbox. The signal is now ref-tagged per call, so a stale
      # message from an earlier call can never match — the next deliver for
      # the same note must NOT consume it and kill a healthy room.
      Process.flag(:trap_exit, true)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "h.md", "content" => "orig"}, actor: "api")

      room = start_bare_room(note.id, "")
      ref = Process.monitor(room)

      # Plant the legacy-shaped stray signal (what a timed-out earlier call
      # would have left behind pre-fix).
      send(self(), {:crdt_deliver_apply_failed, note.id})

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "h.md", note.id, "orig")

      refute_receive {:DOWN, ^ref, :process, ^room, :killed}, 300
      assert CrdtRegistry.lookup(note.id) == room
    end

    test "apply_update failure QUARANTINES the room (killed) — no stale cache survives",
         %{user: user, vault: vault} do
      Process.flag(:trap_exit, true)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "s2.md", "content" => "orig"}, actor: "api")

      # Store VALIDLY-ENCRYPTED garbage: decrypt succeeds, Yex.apply_update fails.
      {:ok, {ct, nonce}} = Engram.Crypto.encrypt_crdt_state("not a yjs update", user, note.id)

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Engram.Fixtures.write_note_body!(note.id,
            crdt_state_ciphertext: ct,
            crdt_state_nonce: nonce
          )
        end)

      room = start_bare_room(note.id, "orig")
      ref = Process.monitor(room)

      capture_log(fn ->
        assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "s2.md", note.id, "orig updated")
      end)

      assert_receive {:DOWN, ^ref, :process, ^room, :killed}, 1000
      assert CrdtRegistry.lookup(note.id) == nil
    end

    test "a row without CRDT state falls back to plaintext ingest (legacy row)",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "l.md", "content" => "orig"}, actor: "api")

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Engram.Fixtures.write_note_body!(note.id,
            crdt_state_ciphertext: nil,
            crdt_state_nonce: nil
          )
        end)

      room = start_bare_room(note.id, "orig")

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "l.md", note.id, "orig updated")

      doc = SharedDoc.get_doc(room)
      assert CrdtBridge.text_of(doc) == "orig updated"
    end

    test "EMPTY content on a stateless live room does NOT wipe the doc (folder-rename data-loss guard)",
         %{user: user, vault: vault} do
      # Regression for the folder-rename cascade: real_note_updates rows are a
      # meta-scan that never loads the content column, so note.content is
      # nil -> "" when broadcast_change reaches deliver_out. A live, unedited
      # room has no persisted CRDT state yet ({:ok, nil}); ingesting "" would
      # diff its body to empty. The cascade only re-paths, so the body must
      # survive. deliver_out must skip the plaintext push (announce still fires).
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "f.md", "content" => "child body"},
          actor: "api"
        )

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Engram.Fixtures.write_note_body!(note.id,
            crdt_state_ciphertext: nil,
            crdt_state_nonce: nil
          )
        end)

      room = start_bare_room(note.id, "child body")
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "renamed/f.md", note.id, "")

      # Body preserved. The pre-fix code wiped this to "".
      doc = SharedDoc.get_doc(room)
      assert CrdtBridge.text_of(doc) == "child body"

      # The discovery announce still fires so clients re-pull the re-pathed doc.
      assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}, 1000
    end
  end

  # The lineage generation (`CrdtGeneration`): a room bound at generation 0
  # just before a compaction committed generation 1 holds the OLD lineage.
  # Folding the row's new-lineage state into it is the #958 doubling, so the
  # check runs inside the room, atomically with the apply, and the room dies.
  describe "deliver_out/5 — the room is another lineage than the row" do
    test "QUARANTINES the room, applies nothing, still announces", %{user: user, vault: vault} do
      Process.flag(:trap_exit, true)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "g.md", "content" => "gen"}, actor: "api")

      # A bare room is generation 0 (it never bound a row); the row moves on.
      room = start_bare_room(note.id, "")
      ref = Process.monitor(room)

      Repo.update_all(from(n in Note, where: n.id == ^note.id), [set: [crdt_generation: 1]],
        skip_tenant_check: true
      )

      me = self()
      handler = "deliver-fence-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:engram, :crdt, :generation_fence],
          fn _, _, meta, _ -> send(me, {:fence, meta.at}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      EngramWeb.Endpoint.subscribe("crdt:#{user.id}:#{vault.id}")

      capture_log(fn ->
        assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "g.md", note.id, "gen")
      end)

      assert_receive {:fence, :deliver}, 1000
      assert_receive {:DOWN, ^ref, :process, ^room, :killed}, 1000
      assert CrdtRegistry.lookup(note.id) == nil
      assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}, 1000
    end

    test "a room of the row's generation takes the state (control)", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "h.md", "content" => "same"}, actor: "api")

      room = start_bare_room(note.id, "")
      assert :ok = CrdtDeliver.deliver_out(user.id, vault.id, "h.md", note.id, "same")
      assert CrdtBridge.text_of(SharedDoc.get_doc(room)) == "same"
    end
  end

  defp start_bare_room(note_id, seed_text) do
    {:ok, room} =
      SharedDoc.start_link(
        [
          doc_name: note_id,
          doc_option: %Yex.Doc.Options{offset_kind: :utf16},
          auto_exit: false
        ],
        name: CrdtRegistry.global_name(note_id)
      )

    on_exit(fn ->
      # The room can terminate on its own between the alive? check and the
      # stop (SharedDoc auto-exits when its last observer leaves), so a bare
      # GenServer.stop races and exits with :noproc. Tolerate an already-dead
      # process rather than crash the on_exit callback.
      try do
        if Process.alive?(room), do: GenServer.stop(room)
      catch
        :exit, _ -> :ok
      end
    end)

    if seed_text do
      SharedDoc.update_doc(room, fn doc ->
        Yex.Text.insert(Yex.Doc.get_text(doc, Engram.Notes.CrdtBridge.text_name()), 0, seed_text)
      end)
    end

    room
  end
end
