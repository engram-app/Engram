defmodule Engram.Notes.CrdtTransportTest do
  # async: false — later tasks in this file spawn :global rooms; keep the whole
  # module on the shared-mode sandbox so room-spawning and read tests coexist.
  use Engram.DataCase, async: false

  import Engram.YjsWire, only: [leb128: 1]

  alias Engram.Notes
  alias Engram.Notes.{CrdtBridge, CrdtRegistry, CrdtTransport, CrdtUpdateLog, Note}
  alias Yex.Sync.SharedDoc

  # Heads are the url-safe base64 of a 32-byte digest (43 chars): readers
  # take them from `note_bodies`, which stores the digest, so a test head
  # must be one.
  @head_x String.duplicate("A", 42) <> "E"
  @head_manual String.duplicate("A", 42) <> "I"

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "TransportTest", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  # Append a crdt_update_log (tail) row SYNCHRONOUSLY, to advance the tail
  # watermark deterministically in the CAS tests. (A real apply_update settles
  # the tail asynchronously — which is exactly the race the CAS guards, but it
  # makes a watermark assertion non-deterministic.) Returns the new row's id.
  defp append_tail_row(user, vault, note_id) do
    {:ok, row} =
      Repo.with_tenant(user.id, fn ->
        %CrdtUpdateLog{}
        |> CrdtUpdateLog.changeset(%{
          note_id: note_id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: <<0>>,
          update_nonce: <<0>>
        })
        |> Repo.insert!()
      end)

    row.id
  end

  defp wait_for_room(note_id, attempts \\ 100) do
    case CrdtRegistry.lookup(note_id) do
      pid when is_pid(pid) -> pid
      nil when attempts > 0 -> Process.sleep(10) && wait_for_room(note_id, attempts - 1)
    end
  end

  # A client update turning the note's text into `text`.
  defp edit(user, vault, note_id, text) do
    {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note_id, nil)
    client = CrdtBridge.new_doc()
    :ok = Yex.apply_update(client, full)
    sv = Yex.encode_state_vector!(client)
    CrdtBridge.ingest_plaintext(client, text)
    {:ok, upd} = Yex.encode_state_as_update(client, sv)
    upd
  end

  describe "apply_update/5 acknowledgement" do
    # A success is an acknowledgement: the client drops its queued copy. Returned
    # before the room's own update_v1 ran, a node crash in between lost an
    # update the client had already let go of.
    test "returns only after the update is in the tail log", %{user: user, vault: vault} do
      prev = Application.get_env(:engram, Engram.Notes.CrdtCheckpointTimer, [])
      on_exit(fn -> Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer, prev) end)

      Application.put_env(:engram, Engram.Notes.CrdtCheckpointTimer,
        settle_ms: 600_000,
        ceiling_ms: 600_000,
        eager_ms: 600_000
      )

      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "Ack/A.md", content: "seed"}, actor: "api")

      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      sv = Yex.encode_state_vector!(client)
      CrdtBridge.ingest_plaintext(client, "seed ACK")
      {:ok, upd} = Yex.encode_state_as_update(client, sv)

      # Hold the room's tail append: the call must not return while it is
      # pending.
      on_exit(Engram.CheckpointInterleave.arm(:before_tail_append))
      task = Task.async(fn -> CrdtTransport.apply_update(user, vault, note.id, upd) end)
      room = wait_for_room(note.id)
      Engram.CheckpointInterleave.await_parked(:before_tail_append, room)
      assert Task.yield(task, 200) == nil, "acknowledged before the tail append"
      Engram.CheckpointInterleave.release(:before_tail_append, room)

      assert {:ok, _} = Task.await(task, 5_000)
      # Snapshot + tail, i.e. what survives the room dying right now. One
      # transaction: the room's exit checkpoint may fold the tail meanwhile.
      assert {:ok, "seed ACK"} =
               Repo.with_tenant!(user.id, fn ->
                 {:ok, row} = Notes.get_note_by_id(user, vault, note.id)
                 Notes.authoritative_content(user, row)
               end)
    end
  end

  # A stored doc on a lineage the client never saw (the checkpoint flatten did
  # this before #958 removed it) lacks the structs a client's state vector
  # names. A room-free delivery diffed against that vector then has
  # missing dependencies, and yrs parks it as pending rather than applying it.
  # Acknowledging that told the client "delivered" for an edit the server does
  # not hold; it is refused instead, so the client resends its full state.
  describe "apply_update/5 with missing dependencies" do
    # Re-seeds the stored state as a fresh lineage with the same text.
    defp reseed_stored!(user, vault, note) do
      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      doc = CrdtBridge.new_doc()
      :ok = Yex.apply_update(doc, full)
      fresh = CrdtBridge.new_doc()
      :ok = CrdtBridge.ingest_plaintext(fresh, CrdtBridge.project_doc(doc))
      {:ok, flat} = Yex.encode_state_as_update(fresh)
      {:ok, {ct, nonce}} = Engram.Crypto.encrypt_crdt_state(flat, user, note.id)

      Repo.with_tenant!(user.id, fn ->
        Engram.Fixtures.write_note_body!(note.id,
          crdt_state_ciphertext: ct,
          crdt_state_nonce: nonce
        )
      end)
    end

    test "a diff against a state vector from another lineage is refused, and nothing of it is kept",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "F/A.md", content: "hello"}, actor: "api")

      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

      # The client holds the old lineage and edits on top of it.
      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      acked_sv = Yex.encode_state_vector!(client)
      CrdtBridge.ingest_plaintext(client, "hello world")
      {:ok, diff} = Yex.encode_state_as_update(client, acked_sv)

      reseed_stored!(user, vault, note)

      assert {:error, :missing_dependencies} =
               CrdtTransport.apply_update(user, vault, note.id, diff)

      assert {:ok, %{update: server}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      probe = CrdtBridge.new_doc()
      :ok = Yex.apply_update(probe, server)
      assert {:ok, nil} = Yex.Doc.get_pending_update(probe)
      assert CrdtBridge.body_of(probe) == "hello"

      # The fallback: the client's full state applies and the two converge.
      # Converge, not "hello world": the client's history and the server's are
      # unrelated, so the merged body can hold both copies (rival lineages).
      # This pins that no acked edit is lost and both sides
      # agree.
      {:ok, whole} = Yex.encode_state_as_update(client)
      assert {:ok, _} = CrdtTransport.apply_update(user, vault, note.id, whole)
      {:ok, %{update: after_}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      :ok = Yex.apply_update(client, after_)
      converged = CrdtBridge.new_doc()
      :ok = Yex.apply_update(converged, after_)
      assert CrdtBridge.body_of(converged) == CrdtBridge.body_of(client)
    end

    # Old plugins send full state; a full state carries its own dependencies.
    test "a full-state delivery is still acknowledged", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "F/B.md", content: "base"}, actor: "api")

      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      CrdtBridge.ingest_plaintext(client, "base more")
      {:ok, whole} = Yex.encode_state_as_update(client)

      assert {:ok, _} = CrdtTransport.apply_update(user, vault, note.id, whole)
    end
  end

  describe "covered?/4 (#658)" do
    setup %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "F/C.md", content: "hello"}, actor: "api")

      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      %{note: note, client: client, full: full}
    end

    test "the server's own state is covered", %{user: user, vault: vault, note: note, full: full} do
      assert CrdtTransport.covered?(user, vault, note.id, full)
    end

    test "an insert is not covered", %{user: user, vault: vault, note: note, client: client} do
      sv = Yex.encode_state_vector!(client)
      Yex.Text.insert(Yex.Doc.get_text(client, "content"), 0, "x")
      {:ok, diff} = Yex.encode_state_as_update(client, sv)
      refute CrdtTransport.covered?(user, vault, note.id, diff)
    end

    test "a delete-only update is not covered", %{
      user: user,
      vault: vault,
      note: note,
      client: client
    } do
      sv = Yex.encode_state_vector!(client)
      Yex.Text.delete(Yex.Doc.get_text(client, "content"), 0, 1)
      {:ok, diff} = Yex.encode_state_as_update(client, sv)
      refute CrdtTransport.covered?(user, vault, note.id, diff)
    end

    test "an update with missing dependencies is not covered", %{
      user: user,
      vault: vault,
      note: note
    } do
      doc = CrdtBridge.new_doc()
      text = Yex.Doc.get_text(doc, "content")
      Yex.Text.insert(text, 0, "abc")
      sv = Yex.encode_state_vector!(doc)
      Yex.Text.insert(text, 3, "def")
      {:ok, diff} = Yex.encode_state_as_update(doc, sv)
      refute CrdtTransport.covered?(user, vault, note.id, diff)
    end

    test "an unknown note is not covered", %{user: user, vault: vault, full: full} do
      refute CrdtTransport.covered?(user, vault, Ecto.UUID.generate(), full)
    end
  end

  describe "read_delta/4" do
    test "full state (since=nil) reconstructs the note text on a fresh client doc",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/A.md", content: "# A\n\nhello", mtime: 1_000.0},
          actor: "api"
        )

      assert {:ok, %{update: update, head: head}} =
               CrdtTransport.read_delta(user, vault, note.id, nil)

      assert is_binary(update) and byte_size(update) > 0
      assert is_binary(head) and byte_size(head) > 0

      # Apply the returned full-state update to a brand-new client doc; it must
      # project the same body the server holds — proof the transport round-trips.
      client = CrdtBridge.new_doc()
      assert :ok = Yex.apply_update(client, update)
      assert CrdtBridge.body_of(client) =~ "hello"
    end

    test "delta (since=client SV) carries only the change after the client's state",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/B.md", content: "# B\n\none", mtime: 1_000.0},
          actor: "api"
        )

      # Client catches up to the current server state, records its SV, THEN the
      # server advances. The delta since that SV must reproduce the new text.
      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      client_sv = Yex.encode_state_vector!(client)

      {:ok, _} =
        Notes.upsert_note(
          user,
          vault,
          %{
            path: "T/B.md",
            content: "# B\n\none two",
            mtime: 2_000.0
          },
          actor: "api"
        )

      assert {:ok, %{update: delta}} = CrdtTransport.read_delta(user, vault, note.id, client_sv)
      assert :ok = Yex.apply_update(client, delta)
      assert CrdtBridge.body_of(client) =~ "two"
    end

    test "unknown note id → {:error, :not_found}", %{user: user, vault: vault} do
      assert {:error, :not_found} =
               CrdtTransport.read_delta(user, vault, Ecto.UUID.generate(), nil)
    end

    test "valid-base64 but non-state-vector since bytes → {:error, :bad_since}, never raises",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/BadSV.md", content: "# X", mtime: 1_000.0},
          actor: "api"
        )

      # A short truncated-varint pattern: the NIF itself rejects it with
      # {:error, {:encoding_exception, _}} (confirmed empirically), no crash.
      assert {:error, :bad_since} =
               CrdtTransport.read_delta(user, vault, note.id, :binary.copy(<<0x80>>, 10))
    end

    test "state vector claiming an implausible entry count → {:error, :bad_since}, never crashes",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/BadSV2.md", content: "# Y", mtime: 1_000.0},
          actor: "api"
        )

      # DELIBERATELY NOT random bytes: <<128, 128, 128, 128, 15>> decodes as a
      # state vector claiming ~2^31 client entries in 5 bytes. Handed directly
      # to Yex.encode_state_as_update/2, this makes the NIF request a ~150 GB
      # allocation; Rust's OOM handler calls abort() (not a catchable panic),
      # which kills the whole BEAM VM process for every user. Confirmed via a
      # throwaway `mix run` script outside the test suite (would otherwise
      # crash the test runner itself). plausible_state_vector?/1 must reject
      # this before it ever reaches the NIF.
      malicious_sv = <<128, 128, 128, 128, 15>>

      assert {:error, :bad_since} =
               CrdtTransport.read_delta(user, vault, note.id, malicious_sv)
    end
  end

  describe "apply_update/4" do
    test "a client update merges losslessly and advances the head", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/C.md", content: "# C\n\nseed", mtime: 1_000.0},
          actor: "api"
        )

      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

      # Build a real client update: catch up, edit locally, encode the delta.
      {:ok, %{update: full, head: head0}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      before_sv = Yex.encode_state_vector!(client)
      CrdtBridge.ingest_plaintext(client, "# C\n\nseed and client edit")
      {:ok, client_update} = Yex.encode_state_as_update(client, before_sv)

      assert {:ok, %{head: head1}} =
               CrdtTransport.apply_update(user, vault, note.id, client_update)

      assert head1 != head0

      # The server now serves the client's edit back to a third, empty reader.
      {:ok, %{update: full2}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      reader = CrdtBridge.new_doc()
      :ok = Yex.apply_update(reader, full2)
      assert CrdtBridge.body_of(reader) =~ "client edit"
    end

    test "garbage bytes → {:error, :invalid_update}", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/D.md", content: "# D", mtime: 1_000.0},
          actor: "api"
        )

      on_exit(fn -> Engram.Notes.CrdtRegistry.terminate_room(note.id) end)

      assert {:error, :invalid_update} =
               CrdtTransport.apply_update(user, vault, note.id, <<255, 254, 253, 0, 1, 2>>)
    end

    test "note in another vault → {:error, :not_found}", %{user: user, vault: vault} do
      assert {:error, :not_found} =
               CrdtTransport.apply_update(user, vault, Ecto.UUID.generate(), <<0, 0>>)
    end

    # The existence check is bind's own note read: no separate transaction,
    # and no users read (the user comes from Engram.Cache).
    test "a cold apply reads the note once and the user from the cache", ctx do
      %{user: user, vault: vault} = ctx
      {:ok, note} = Notes.upsert_note(user, vault, %{path: "T/Q.md", content: "q"}, actor: "api")
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      upd = edit(user, vault, note.id, "q edit")
      Engram.Accounts.get_user(user.id)

      {result, qs} =
        Engram.QueryRecorder.record(fn ->
          CrdtTransport.apply_update(user, vault, note.id, upd)
        end)

      assert {:ok, _} = result
      report = Engram.QueryRecorder.format(qs)
      assert [_] = Enum.filter(qs, &(&1.source == "notes" and &1.sql =~ ~r/^SELECT/)), report
      refute Enum.any?(qs, &(&1.source == "users")), report
    end

    test "a deleted note → {:error, :not_found}, and no room is left", ctx do
      %{user: user, vault: vault} = ctx

      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/Del.md", content: "d"}, actor: "api")

      upd = edit(user, vault, note.id, "d edit")
      :ok = Notes.delete_note(user, vault, "T/Del.md")

      assert {:error, :not_found} = CrdtTransport.apply_update(user, vault, note.id, upd)
      refute CrdtRegistry.lookup(note.id)
    end

    # A delete stops the note's room, so a write to the trashed note (here a
    # room-free one) finds no room and no live row: nothing is materialized
    # into the trashed row, no seq bump, no jobs.
    test "a write after the delete of a note with an open room changes nothing", ctx do
      %{user: user, vault: vault} = ctx

      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/Open.md", content: "o"}, actor: "api")

      {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      upd = edit(user, vault, note.id, "o edit")

      :ok = Notes.delete_note(user, vault, "T/Open.md")
      seq = Repo.with_tenant!(user.id, fn -> Engram.Fixtures.raw_note!(note.id).seq end)
      Repo.delete_all(Oban.Job)

      result =
        Task.async(fn -> CrdtTransport.apply_update(user, vault, note.id, upd) end)
        |> Task.await(5_000)

      if Process.alive?(room), do: SharedDoc.unobserve(room)
      ref = Process.monitor(room)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

      assert result == {:error, :not_found}
      assert Repo.with_tenant!(user.id, fn -> Engram.Fixtures.raw_note!(note.id).seq end) == seq
      assert Repo.all(Oban.Job) == []
    end

    test "a batch delete stops the notes' open rooms", %{user: user, vault: vault} do
      {:ok, note} = Notes.upsert_note(user, vault, %{path: "T/B.md", content: "b"}, actor: "api")
      {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)
      ref = Process.monitor(room)

      assert {:ok, %{deleted: 1}} = Notes.batch_delete_notes(user, vault, [note.id])
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
      refute CrdtRegistry.lookup(note.id)
    end

    test "a folder delete stops its notes' open rooms", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "Gone/F.md", content: "f"}, actor: "api")

      {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)
      ref = Process.monitor(room)

      assert {:ok, _} = Notes.delete_folder(user, vault, "Gone")
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
      refute CrdtRegistry.lookup(note.id)
    end

    test "a resident room of another vault → {:error, :not_found}, nothing applied", ctx do
      %{user: user, vault: vault} = ctx

      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/Own.md", content: "own"}, actor: "api")

      {:ok, other, _} = Engram.Vaults.register_vault(user, "Other", Ecto.UUID.generate())
      {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      upd = edit(user, vault, note.id, "own edit")

      assert {:error, :not_found} = CrdtTransport.apply_update(user, other, note.id, upd)
      assert CrdtBridge.text_of(SharedDoc.get_doc(room)) == "own"
    end

    # Ownership is checked at the door, before the caller becomes an observer
    # of the room: a foreign caller must never be registered on another
    # tenant's live room, even though the write inside it would be refused.
    test "a foreign caller is refused before it observes another tenant's room", ctx do
      %{user: user, vault: vault} = ctx

      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/Theirs.md", content: "theirs"}, actor: "api")

      {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      upd = edit(user, vault, note.id, "foreign edit")

      intruder = insert(:user)
      intruder_vault = insert(:vault, user: intruder)

      # The intruder stays alive after its call, so an observer registration
      # it left behind would still show as a monitor held by the room.
      test_pid = self()

      intruder_pid =
        spawn(fn ->
          send(
            test_pid,
            {:applied, CrdtTransport.apply_update(intruder, intruder_vault, note.id, upd)}
          )

          receive do: (:done -> :ok)
        end)

      on_exit(fn -> send(intruder_pid, :done) end)
      assert_receive {:applied, {:error, :not_found}}, 5_000

      {:monitors, monitors} = Process.info(room, :monitors)

      refute {:process, intruder_pid} in monitors,
             "the foreign caller was registered as an observer"

      assert CrdtBridge.text_of(SharedDoc.get_doc(room)) == "theirs"
    end

    test "the owner still observes and applies through a resident room", ctx do
      %{user: user, vault: vault} = ctx

      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/Mine.md", content: "mine"}, actor: "api")

      {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      upd = edit(user, vault, note.id, "mine edited")

      assert {:ok, %{head: _}} = CrdtTransport.apply_update(user, vault, note.id, upd)
      assert CrdtBridge.text_of(SharedDoc.get_doc(room)) == "mine edited"
    end

    test "apply_update observes so the room reaps when the caller exits (no immortal-room leak)",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "T/Leak.md", content: "# Leak", mtime: 1_000.0},
          actor: "api"
        )

      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      before_sv = Yex.encode_state_vector!(client)
      CrdtBridge.ingest_plaintext(client, "# Leak edit")
      {:ok, upd} = Yex.encode_state_as_update(client, before_sv)

      test_pid = self()

      caller =
        spawn(fn ->
          {:ok, _} = CrdtTransport.apply_update(user, vault, note.id, upd)
          send(test_pid, :applied)
        end)

      caller_ref = Process.monitor(caller)
      assert_receive :applied, 5000

      # The room exists (the apply started/observed it); capture + monitor it.
      room = CrdtRegistry.lookup(note.id)
      assert is_pid(room), "apply_update should have started the room"
      room_ref = Process.monitor(room)

      # Caller process exits → its observer :DOWN → room (sole observer) must reap.
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, _}, 5000
      assert_receive {:DOWN, ^room_ref, :process, ^room, _}, 5000
    end
  end

  describe "crdt_head maintenance" do
    test "a room edit invalidates a warmed crdt_head; backfill_head re-warms to the new head",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "MH/A.md", content: "# A\n\nseed", mtime: 1_000.0},
          actor: "api"
        )

      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)

      # Warm the column so we can prove the edit INVALIDATES it (not just that a
      # never-set column stays NULL).
      _ = CrdtTransport.backfill_head(user, vault, note.id)
      {:ok, warmed} = Notes.get_note_by_id(user, vault, note.id)
      refute is_nil(warmed.crdt_head)

      {:ok, %{update: full}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      client = CrdtBridge.new_doc()
      :ok = Yex.apply_update(client, full)
      before_sv = Yex.encode_state_vector!(client)
      CrdtBridge.ingest_plaintext(client, "# A\n\nseed and edit")
      {:ok, upd} = Yex.encode_state_as_update(client, before_sv)

      {:ok, %{head: head}} = CrdtTransport.apply_update(user, vault, note.id, upd)

      # The tail append (update_v1) invalidated the stale head...
      {:ok, invalidated} = Notes.get_note_by_id(user, vault, note.id)
      assert is_nil(invalidated.crdt_head), "a room edit must invalidate the cached head"

      # ...and backfill_head re-warms to the authoritative post-edit head.
      {:ok, healed} = CrdtTransport.backfill_head(user, vault, note.id)
      assert healed == head
    end

    test "a REST edit invalidates the head so backfill_head reflects the new state",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "MH/D.md", content: "# D\n\none", mtime: 1_000.0},
          actor: "api"
        )

      {:ok, h0} = CrdtTransport.backfill_head(user, vault, note.id)
      assert is_binary(h0)

      # A REST update rewrites crdt_state via maybe_merge_crdt; the trigger
      # nulls crdt_head so a stale head cannot survive the content change.
      {:ok, _} =
        Notes.upsert_note(
          user,
          vault,
          %{
            path: "MH/D.md",
            content: "# D\n\none two",
            mtime: 2_000.0
          },
          actor: "api"
        )

      {:ok, mid} = Notes.get_note_by_id(user, vault, note.id)
      assert is_nil(mid.crdt_head), "trigger must invalidate crdt_head on a crdt_state change"

      {:ok, h1} = CrdtTransport.backfill_head(user, vault, note.id)
      assert h1 != h0, "head must advance after a REST edit"
    end

    test "backfill_head computes, persists, and returns a head matching read_delta",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "MH/E.md", content: "# E", mtime: 1_000.0},
          actor: "api"
        )

      assert {:ok, head} = CrdtTransport.backfill_head(user, vault, note.id)
      {:ok, %{head: rd_head}} = CrdtTransport.read_delta(user, vault, note.id, nil)
      assert head == rd_head

      {:ok, reloaded} = Notes.get_note_by_id(user, vault, note.id)
      assert reloaded.crdt_head == head
    end

    test "backfill_head returns :not_found for an unknown note", %{user: user, vault: vault} do
      assert {:error, :not_found} =
               CrdtTransport.backfill_head(user, vault, Ecto.UUID.generate())
    end

    test "store_head_if_unchanged persists when the tail watermark still matches (CAS accept)",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            path: "MH/CAS1.md",
            content: "# C\n\nseed",
            mtime: 1_000.0
          },
          actor: "api"
        )

      # Advance the tail so the watermark is a real row, then store against it.
      append_tail_row(user, vault, note.id)
      wm = CrdtTransport.tail_watermark(user, note.id)

      assert {:ok, {1, nil}} = CrdtTransport.store_head_if_unchanged(user, note.id, @head_x, wm)
      {:ok, reloaded} = Notes.get_note_by_id(user, vault, note.id)
      assert reloaded.crdt_head == @head_x
    end

    test "store_head_if_unchanged does NOT persist when the tail advanced under it (CAS reject)",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            path: "MH/CAS2.md",
            content: "# C\n\none",
            mtime: 1_000.0
          },
          actor: "api"
        )

      append_tail_row(user, vault, note.id)
      stale_wm = CrdtTransport.tail_watermark(user, note.id)

      # A concurrent edit appends another tail row AFTER the watermark was taken —
      # exactly the race the CAS guards. The self-heal's head (computed from the
      # pre-edit tail) must be refused (0 rows), leaving NULL for the next poll.
      append_tail_row(user, vault, note.id)

      assert {:ok, {0, nil}} =
               CrdtTransport.store_head_if_unchanged(user, note.id, "STALEHEAD", stale_wm)

      {:ok, reloaded} = Notes.get_note_by_id(user, vault, note.id)
      assert is_nil(reloaded.crdt_head), "a stale-watermark store must leave the column NULL"
    end

    test "any CRDT state write (a new nonce) invalidates a warmed crdt_head (invalidation trigger)",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "MH/TRG.md", content: "# T", mtime: 1_000.0},
          actor: "api"
        )

      _ = CrdtTransport.backfill_head(user, vault, note.id)
      {:ok, warmed} = Notes.get_note_by_id(user, vault, note.id)
      refute is_nil(warmed.crdt_head)

      # Rewrite the CRDT state's nonce directly, as every state writer does
      # (a fresh nonce per encryption): the BEFORE UPDATE OF crdt_state_nonce
      # trigger must NULL crdt_head, structurally covering the checkpoint
      # snapshot writer (and any future one), not just the REST
      # maybe_merge_crdt path the round-trip test exercises.
      {:ok, {1, nil}} =
        Repo.with_tenant(user.id, fn ->
          from(n in Note, where: n.id == ^note.id)
          |> Repo.update_all(set: [crdt_state_nonce: <<1>> <> :crypto.strong_rand_bytes(12)])
        end)

      Engram.Fixtures.mirror_body!(note.id)

      {:ok, reloaded} = Notes.get_note_by_id(user, vault, note.id)

      assert is_nil(reloaded.crdt_head),
             "a crdt_state write must invalidate the head via the trigger"
    end

    test "a crdt_head-only write does NOT fire the invalidation trigger (column-scoped)",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{path: "MH/COL.md", content: "# C", mtime: 1_000.0},
          actor: "api"
        )

      _ = CrdtTransport.backfill_head(user, vault, note.id)
      {:ok, warmed} = Notes.get_note_by_id(user, vault, note.id)
      head = warmed.crdt_head
      refute is_nil(head)

      # Writing ONLY crdt_head (as update_v1/store_head do) must not re-trip the
      # BEFORE UPDATE OF crdt_state_nonce trigger and null it back out.
      {:ok, {1, nil}} =
        Repo.with_tenant(user.id, fn ->
          from(n in Note, where: n.id == ^note.id)
          |> Repo.update_all(set: [crdt_head: @head_manual])
        end)

      Engram.Fixtures.mirror_body!(note.id)

      {:ok, reloaded} = Notes.get_note_by_id(user, vault, note.id)
      assert reloaded.crdt_head == @head_manual, "trigger must not fire on a crdt_head-only write"
    end
  end

  describe "safe_wire_frame?/1 (P0 #989 — WS state-vector DoS guard)" do
    test "real step2 and update frames from y_ex's own encoder are allowed; other message types pass" do
      doc = CrdtBridge.new_doc()
      Yex.Text.insert(Yex.Doc.get_text(doc, "content"), 0, "hello")
      {:ok, update} = Yex.encode_state_as_update(doc)

      for kind <- [:sync_step2, :sync_update] do
        {:ok, frame} = Yex.Sync.message_encode({:sync, {kind, update}})
        assert CrdtTransport.safe_wire_frame?(frame), "#{kind}"
      end

      assert CrdtTransport.safe_wire_frame?(<<3>>), "query awareness"
      assert CrdtTransport.safe_wire_frame?(<<7, 7, 7>>), "not a sync message"
    end

    test "step2 and update frames whose update does not walk are rejected" do
      # Payload length past the end, and an empty update.
      refute CrdtTransport.safe_wire_frame?(<<0, 1, 5>>)
      refute CrdtTransport.safe_wire_frame?(<<0, 2, 9>>)
      refute CrdtTransport.safe_wire_frame?(<<0, 2, 0>>)
    end

    test "an update whose delete set claims ~4e9 ranges is rejected (never reaches y_ex)" do
      # No structs; one delete-set client claiming u32::MAX ranges in 5
      # bytes. Pure byte math here, never handed to a yrs decoder.
      update = <<0, 1, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>

      for kind <- [1, 2] do
        refute CrdtTransport.safe_wire_frame?(<<0, kind, byte_size(update)>> <> update)
      end

      refute CrdtTransport.safe_update?(update)
    end

    test "a message or sync tag longer than one byte is rejected" do
      update = <<0, 1, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>
      body = <<1, byte_size(update)>> <> update
      # yrs reads this five-byte tag as sync (its u32 varint wraps).
      refute CrdtTransport.safe_wire_frame?(<<0x80, 0x80, 0x80, 0x80, 0x10>> <> body)
      # A two-byte step tag around a real update.
      doc = CrdtBridge.new_doc()
      Yex.Text.insert(Yex.Doc.get_text(doc, "content"), 0, "hello")
      {:ok, real} = Yex.encode_state_as_update(doc)
      refute CrdtTransport.safe_wire_frame?(<<0, 0x81, 0x00>> <> leb128(byte_size(real)) <> real)
      assert CrdtTransport.safe_wire_frame?(<<0, 1>> <> leb128(byte_size(real)) <> real)
      refute CrdtTransport.safe_wire_frame?(<<>>)
    end

    test "an update nesting Any values thousands deep is rejected" do
      # One item at root "m" holding ContentAny: 5,000 arrays of one, a null.
      nested = :binary.copy(<<117, 1>>, 5_000) <> <<126>>
      update = <<1, 1, 1, 0, 0x28, 1, 1, ?m, 1, ?k, 1>> <> nested <> <<0>>
      frame = <<0, 2>> <> leb128(byte_size(update)) <> update
      refute CrdtTransport.safe_wire_frame?(frame)
    end

    test "a real step1 frame built by the library's own encoder is allowed" do
      # Build the frame through y_ex's OWN encoder rather than hand-rolling the
      # varUint8Array prefix, so this pins the guard's length-prefix unwrap to
      # the actual library wire format — a future format drift breaks this test
      # instead of silently diverging. message_encode is a pure NIF (no
      # allocation bomb).
      sv = Yex.encode_state_vector!(CrdtBridge.new_doc())
      {:ok, frame} = Yex.Sync.message_encode({:sync, {:sync_step1, sv}})
      assert <<0, 0, _::binary>> = frame
      assert CrdtTransport.safe_wire_frame?(frame)
    end

    test "a step1 with a crafted implausible state vector is rejected (never reaches the NIF)" do
      # DELIBERATELY DETERMINISTIC: <<128, 128, 128, 128, 15>> decodes as a
      # vector claiming ~2^31 client entries in 5 bytes. Random bytes here have
      # crashed the whole VM in the past; safe_wire_frame?/1 must reject via
      # pure byte math, never handing this to Yex.encode_state_as_update/2.
      malicious_sv = <<128, 128, 128, 128, 15>>
      frame = <<0, 0, byte_size(malicious_sv)>> <> malicious_sv
      refute CrdtTransport.safe_wire_frame?(frame)
    end

    test "a step1 whose length prefix claims more bytes than are present is rejected" do
      # Claims a 10-byte state vector but only 2 bytes follow the prefix.
      refute CrdtTransport.safe_wire_frame?(<<0, 0, 10, 1, 2>>)
    end

    test "a bare or empty-vector step1 fails closed" do
      refute CrdtTransport.safe_wire_frame?(<<0, 0>>)
      refute CrdtTransport.safe_wire_frame?(<<0, 0, 0>>)
    end
  end
end
