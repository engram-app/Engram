defmodule EngramWeb.CrdtDocUpdateDedupTest do
  @moduledoc """
  `crdt_doc_update` frames that carry `update_id` (the lowercase hex SHA-256
  of `b64`): an exact repeat of an update this node already applied is acked
  without starting the note's room (`Engram.Notes.DocUpdateDedup`). A frame
  with no id, or a malformed one, applies exactly as before, and a terminated
  room (delete, vault delete, quarantine) invalidates the note's entries.

  async: false on purpose: the room-start telemetry carries no note id, and
  ExUnit runs sync modules alone, so every start seen here is this test's.
  """
  use EngramWeb.ChannelCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtRegistry}

  @room_start [:engram, :crdt, :room_start]
  @dedup_hit [:engram, :crdt, :doc_update_dedup]

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    on_exit(fn -> EngramWeb.RateLimiter.reset_buckets!() end)

    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "DedupTest", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "dedup.md", "content" => "base"}, actor: "api")

    {:ok, _, joined} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{"crdt_proto" => 2}
      )

    Sandbox.allow(Repo, self(), joined.channel_pid)

    me = self()
    handler = "doc-update-dedup-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler,
        [@room_start, @dedup_hit],
        fn event, _measurements, meta, _ -> send(me, {:telemetry, event, meta}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    %{socket: joined, user: user, vault: vault, note: note}
  end

  defp frame_b64(socket, id, prefix) do
    ref = push(socket, "crdt_doc_state", %{"doc_id" => id})
    assert_reply ref, :ok, %{b64: state}
    {:ok, doc} = CrdtBridge.doc_from_state(Base.decode64!(state))
    Yex.Text.insert(Yex.Doc.get_text(doc, "content"), 0, prefix)
    {:ok, update} = Yex.encode_state_as_update(doc)
    {:ok, frame} = Yex.Sync.message_encode({:sync, {:sync_update, update}})
    Base.encode64(frame)
  end

  defp doc_update(socket, id, b64, extra) do
    ref = push(socket, "crdt_doc_update", Map.merge(%{"doc_id" => id, "b64" => b64}, extra))
    assert_reply ref, :ok, %{doc_id: ^id, head: head}, 3000
    head
  end

  # The applier's room exits once the apply returns (it checkpoints on the way
  # out), so a later frame for the note has to START a room to apply.
  defp await_no_room(note_id, tries \\ 100) do
    cond do
      CrdtRegistry.lookup(note_id) == nil -> :ok
      tries == 0 -> flunk("the room for #{note_id} never exited")
      true -> Process.sleep(30) && await_no_room(note_id, tries - 1)
    end
  end

  # First delivery: applies (a room starts) and is remembered.
  defp first_delivery(socket, note) do
    b64 = frame_b64(socket, note.id, "Q-")
    id = Crypto.sha256_hex(b64)
    head = doc_update(socket, note.id, b64, %{"update_id" => id})
    assert_receive {:telemetry, @room_start, %{source: :room_free_update}}, 1000
    :ok = await_no_room(note.id)
    drain_telemetry()
    {b64, id, head}
  end

  defp drain_telemetry do
    receive do
      {:telemetry, _, _} -> drain_telemetry()
    after
      0 -> :ok
    end
  end

  test "an exact repeat with the same update_id is acked without starting a room", %{
    socket: socket,
    note: note
  } do
    {b64, id, head} = first_delivery(socket, note)

    assert doc_update(socket, note.id, b64, %{"update_id" => id}) == head
    assert_receive {:telemetry, @dedup_hit, _}, 1000
    refute_receive {:telemetry, @room_start, _}, 300
    assert CrdtRegistry.lookup(note.id) == nil
  end

  test "a repeat WITHOUT update_id applies as before", %{socket: socket, note: note} do
    {b64, _id, _head} = first_delivery(socket, note)

    _ = doc_update(socket, note.id, b64, %{})
    assert_receive {:telemetry, @room_start, %{source: :room_free_update}}, 1000
    refute_received {:telemetry, @dedup_hit, _}
  end

  test "a malformed update_id is treated as absent: applied, never refused", %{
    socket: socket,
    note: note
  } do
    {b64, id, _head} = first_delivery(socket, note)

    for bad <- [String.upcase(id), String.slice(id, 0, 63), id <> "0", 12_345, nil, "zz"] do
      _ = doc_update(socket, note.id, b64, %{"update_id" => bad})
      assert_receive {:telemetry, @room_start, %{source: :room_free_update}}, 1000
      refute_received {:telemetry, @dedup_hit, _}
      :ok = await_no_room(note.id)
    end
  end

  test "an update_id that is not the hash of b64 never hits", %{socket: socket, note: note} do
    {_b64, id, _head} = first_delivery(socket, note)

    # Different bytes claiming the remembered id: the id is checked against
    # the bytes, so this applies (and its edit lands) instead of being dropped.
    other = frame_b64(socket, note.id, "OTHER-")
    _ = doc_update(socket, note.id, other, %{"update_id" => id})
    assert_receive {:telemetry, @room_start, %{source: :room_free_update}}, 1000
    refute_received {:telemetry, @dedup_hit, _}
  end

  test "a different update_id applies", %{socket: socket, note: note} do
    {_b64, _id, _head} = first_delivery(socket, note)

    other = frame_b64(socket, note.id, "NEXT-")
    _ = doc_update(socket, note.id, other, %{"update_id" => Crypto.sha256_hex(other)})
    assert_receive {:telemetry, @room_start, %{source: :room_free_update}}, 1000
    refute_received {:telemetry, @dedup_hit, _}
  end

  test "terminating the note's room invalidates its remembered updates", %{
    socket: socket,
    note: note
  } do
    {b64, id, _head} = first_delivery(socket, note)

    # What every delete / vault delete / quarantine / reseed path calls.
    :ok = CrdtRegistry.terminate_room(note.id)

    _ = doc_update(socket, note.id, b64, %{"update_id" => id})
    assert_receive {:telemetry, @room_start, %{source: :room_free_update}}, 1000
    refute_received {:telemetry, @dedup_hit, _}
  end

  test "a deleted note answers note_not_found, not a remembered ack", %{
    socket: socket,
    user: user,
    vault: vault,
    note: note
  } do
    {b64, id, _head} = first_delivery(socket, note)

    assert :deleted = Notes.delete_note_reporting(user, vault, "dedup.md")

    ref =
      push(socket, "crdt_doc_update", %{"doc_id" => note.id, "b64" => b64, "update_id" => id})

    assert_reply ref, :error, %{reason: "note_not_found"}, 3000
    refute_received {:telemetry, @dedup_hit, _}
  end
end
