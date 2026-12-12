defmodule EngramWeb.CrdtChannelGenerationTest do
  @moduledoc """
  (c) The lineage generation fence on every channel entry point. Once a note
  is compacted (`Engram.Notes.CrdtCompaction`) to generation 1, a frame of
  generation 0, or with no `gen` at all (every released plugin), is refused
  with `lineage_stale` and never reaches the doc, and no generation 1 bytes
  are served to it. Merging the two lineages is the #958 doubling.

  async: false: rooms are `:global` and the compaction kills them.
  """
  use EngramWeb.ChannelCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtCompaction, CrdtGeneration}

  @path "fenced.md"
  @body Enum.map_join(1..10, "", &"Fenced line #{&1} with some words in it.\n")

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    on_exit(fn -> EngramWeb.RateLimiter.reset_buckets!() end)

    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "GenFence", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => @path, "content" => @body}, actor: "api")

    old_state = bloat!(user, note)

    assert {:ok, %{generation: 1}} =
             CrdtCompaction.compact(user, note.id,
               min_state_bytes: 1,
               min_ratio: 1.0,
               generation_floor: 0
             )

    {:ok, _, socket} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{"crdt_proto" => 2}
      )

    Sandbox.allow(Repo, self(), socket.channel_pid)

    %{socket: socket, user: user, vault: vault, note: note, old_state: old_state}
  end

  defp bloat!(user, note) do
    {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(note.id), user)
    opts = CrdtBridge.merge_opts(@path)

    bloated =
      Enum.reduce(1..60, state, fn _, acc ->
        {:ok, doc} = CrdtBridge.doc_from_state(acc)
        {:ok, _} = CrdtBridge.merge_plaintext_into_doc(doc, @body <> "x", opts)
        {:ok, _} = CrdtBridge.merge_plaintext_into_doc(doc, @body, opts)
        {:ok, next} = Yex.encode_state_as_update(doc)
        next
      end)

    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(bloated, user, note.id)

    Engram.Fixtures.write_note_body!(note.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)

    bloated
  end

  defp stored_text(user, note_id) do
    {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(note_id), user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    CrdtBridge.project(doc, @path)
  end

  # The old-lineage device: its doc plus an edit, as a sync_update frame.
  defp old_edit(old_state) do
    {:ok, doc} = CrdtBridge.doc_from_state(old_state)

    {:ok, _} =
      CrdtBridge.merge_plaintext_into_doc(doc, "STALE\n" <> @body, CrdtBridge.merge_opts(@path))

    {:ok, update} = Yex.encode_state_as_update(doc)
    update
  end

  defp b64_frame(msg) do
    {:ok, frame} = Yex.Sync.message_encode({:sync, msg})
    Base.encode64(frame)
  end

  defp step1(state) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    {:ok, sv} = Yex.encode_state_vector(doc)
    b64_frame({:sync_step1, sv})
  end

  defp stale_reply(ref, note_id) do
    assert_reply ref, :error, %{reason: "lineage_stale", gen: 1, doc_id: ^note_id}, 3000
  end

  test "crdt_msg: a STEP1 with no gen is refused, no bytes pushed", ctx do
    ref = push(ctx.socket, "crdt_msg", %{"doc_id" => ctx.note.id, "b64" => step1(ctx.old_state)})
    stale_reply(ref, ctx.note.id)
    refute_push "crdt_msg", %{"doc_id" => _}, 200
  end

  test "crdt_msg: an update of generation 0 never reaches the doc", ctx do
    b64 = b64_frame({:sync_update, old_edit(ctx.old_state)})

    ref = push(ctx.socket, "crdt_msg", %{"doc_id" => ctx.note.id, "b64" => b64, "gen" => 0})
    stale_reply(ref, ctx.note.id)
    assert stored_text(ctx.user, ctx.note.id) == @body
  end

  test "crdt_msg: generation 1 joins, and the room's bytes carry gen 1", ctx do
    {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(ctx.note.id), ctx.user)

    ref =
      push(ctx.socket, "crdt_msg", %{"doc_id" => ctx.note.id, "b64" => step1(state), "gen" => 1})

    assert_reply ref, :ok, _, 3000
    note_id = ctx.note.id
    assert_push "crdt_msg", %{"doc_id" => ^note_id, "gen" => 1}, 3000
  end

  test "crdt_doc_update: generation 0 is refused, text unchanged", ctx do
    b64 = b64_frame({:sync_update, old_edit(ctx.old_state)})

    ref = push(ctx.socket, "crdt_doc_update", %{"doc_id" => ctx.note.id, "b64" => b64})
    stale_reply(ref, ctx.note.id)
    assert stored_text(ctx.user, ctx.note.id) == @body
  end

  test "crdt_doc_update: generation 1 applies", ctx do
    {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(ctx.note.id), ctx.user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)

    {:ok, _} =
      CrdtBridge.merge_plaintext_into_doc(doc, @body <> "NEW\n", CrdtBridge.merge_opts(@path))

    {:ok, update} = Yex.encode_state_as_update(doc)

    ref =
      push(ctx.socket, "crdt_doc_update", %{
        "doc_id" => ctx.note.id,
        "b64" => b64_frame({:sync_update, update}),
        "gen" => 1
      })

    assert_reply ref, :ok, %{head: _}, 3000
  end

  test "crdt_doc_state: no gen is refused; adopt or gen 1 is served with gen", ctx do
    id = ctx.note.id

    ref = push(ctx.socket, "crdt_doc_state", %{"doc_id" => id})
    stale_reply(ref, id)

    ref = push(ctx.socket, "crdt_doc_state", %{"doc_id" => id, "adopt" => true})
    assert_reply ref, :ok, %{doc_id: ^id, gen: 1, b64: b64}, 3000
    {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(b64))
    assert CrdtBridge.project(doc, @path) == @body

    ref = push(ctx.socket, "crdt_doc_state", %{"doc_id" => id, "gen" => 1})
    assert_reply ref, :ok, %{gen: 1}, 3000
  end

  test "a malformed gen is refused", ctx do
    ref = push(ctx.socket, "crdt_doc_state", %{"doc_id" => ctx.note.id, "gen" => "1"})
    assert_reply ref, :error, %{reason: "bad_generation"}, 3000
  end

  test "crdt_rebase: the stale device's edit lands once", ctx do
    id = ctx.note.id

    ref =
      push(ctx.socket, "crdt_rebase", %{
        "doc_id" => id,
        "gen" => 0,
        "b64" => Base.encode64(old_edit(ctx.old_state))
      })

    assert_reply ref, :ok, %{doc_id: ^id, gen: 1, outcome: "rebased"}, 5000

    {:ok, served} = Notes.get_note(ctx.user, ctx.vault, @path)
    assert served.content == "STALE\n" <> @body

    ref =
      push(ctx.socket, "crdt_rebase", %{
        "doc_id" => id,
        "gen" => 1,
        "b64" => Base.encode64(old_edit(ctx.old_state))
      })

    assert_reply ref, :error, %{reason: "lineage_current", gen: 1}, 5000
  end

  # A database restored from before the compaction: the row is back at
  # generation 0 while this device's doc is generation 1. Its frame is never
  # applied, and the reply names the row's generation so the client can
  # adopt instead of retrying forever.
  test "crdt_msg: a client ahead of a restored row is told the row's gen", ctx do
    {:ok, gen1_state} =
      Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(ctx.note.id), ctx.user)

    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(ctx.old_state, ctx.user, ctx.note.id)

    Engram.Fixtures.write_note_body!(ctx.note.id,
      crdt_state_ciphertext: ct,
      crdt_state_nonce: nonce
    )

    Repo.update_all(
      from(n in Engram.Notes.Note, where: n.id == ^ctx.note.id),
      [set: [crdt_generation: 0]],
      skip_tenant_check: true
    )

    ref =
      push(ctx.socket, "crdt_msg", %{
        "doc_id" => ctx.note.id,
        "b64" => step1(gen1_state),
        "gen" => 1
      })

    note_id = ctx.note.id
    assert_reply ref, :error, %{reason: "room_unavailable", gen: 0, doc_id: ^note_id}, 3000
    refute_push "crdt_msg", %{"doc_id" => ^note_id}, 200
  end

  test "(f) a compacted note's fan-out is an event old plugins do not handle" do
    assert {"note_yjs_update", %{"b64" => "x"}} = CrdtGeneration.fanout(0, %{"b64" => "x"})

    assert {"note_yjs_update_gen", %{"b64" => "x", "gen" => 2}} =
             CrdtGeneration.fanout(2, %{"b64" => "x"})
  end
end
