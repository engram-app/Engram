defmodule Engram.Notes.CrdtBindKeylessTest do
  # Staging 2026-11-29 (release N): the CRDT room's bind read a note with no
  # location columns, so a keyless note (N's write shape, gate open) looked
  # unanchored: `location keyless stamp not anchored` at error on every room
  # open, `keyless_unanchored` bumped, and its path unread, so a keyless
  # `.canvas` / `.base` was taken for markdown and its CRLFs healed away.
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Engram.{Fixtures, KeylessNotes, Notes, ServiceConfig, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtPersistence}

  setup do
    :ok = KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = ServiceConfig.put_override(:path_write_gate, true)
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "Bind", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp keyless!(user, vault, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    assert is_nil(Fixtures.raw_note!(note.id).path_hmac)
    note
  end

  defp bind(user, note) do
    st = %{user_id: user.id, vault_id: note.vault_id, note_id: note.id}
    doc = CrdtBridge.new_doc()
    {CrdtPersistence.bind(st, note.id, doc), doc}
  end

  test "binding a keyless note logs no error and counts nothing", %{user: u, vault: v} do
    note = keyless!(u, v, "A/x.md", "# X\n\nbody")

    ref =
      :telemetry_test.attach_event_handlers(self(), [[:engram, :location, :keyless_unanchored]])

    log = capture_log(fn -> bind(u, note) end)

    refute log =~ "location keyless stamp not anchored"
    refute_received {[:engram, :location, :keyless_unanchored], ^ref, _, _}
  end

  # F4: a canvas is parsed into the codec's maps and round-trips as their projection.
  test "a keyless .canvas round-trips as its projection through a room open and save",
       %{user: u, vault: v} do
    bytes = ~s({"nodes": [],\r\n "edges": []}\r\n)
    skeleton = "{\n\t\"nodes\": [],\n\t\"edges\": []\n}"
    note = keyless!(u, v, "B/board.canvas", bytes)
    {state, doc} = bind(u, note)

    assert CrdtBridge.body_of(doc) == ""
    assert CrdtBridge.project(doc, "B/board.canvas") == skeleton
    _ = CrdtPersistence.unbind(state, note.id, doc)

    assert {:ok, %{content: ^skeleton}} = Notes.get_note(u, v, "B/board.canvas")
  end

  for ext <- ~w(base) do
    test "a keyless .#{ext} round-trips byte-identical through a room open and save",
         %{user: u, vault: v} do
      bytes = ~s({"nodes": [],\r\n "edges": []}\r\n)
      note = keyless!(u, v, "B/board.#{unquote(ext)}", bytes)
      {state, doc} = bind(u, note)

      # Not taken for markdown: the open-time heal left its CRLFs.
      assert CrdtBridge.text_of(doc) == bytes
      _ = CrdtPersistence.unbind(state, note.id, doc)

      assert {:ok, %{content: ^bytes}} = Notes.get_note(u, v, "B/board.#{unquote(ext)}")
    end
  end
end
