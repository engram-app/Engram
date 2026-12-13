defmodule Engram.Notes.CrdtRoomLabelTest do
  @moduledoc """
  Note and index rooms carry a process label, so the WebSocket poller can
  attribute the binaries and mail they hold to `note_room` / `index_room`
  instead of `other`. The label is the room kind only: never a note, vault
  or user id.
  """
  use Engram.DataCase, async: false

  alias Engram.{Crypto, Notes, Vaults}
  alias Engram.Notes.{CrdtIndexRegistry, CrdtRegistry, CrdtRoom}
  alias Engram.Telemetry.WebSocketPoller

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "RoomLabel", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  test "a note room is labelled as a note room", %{user: user, vault: vault} do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "l.md", "content" => "x"}, actor: "api")

    # Observed, so the room cannot auto-exit before the reads below.
    {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)

    # Read as the poller reads it. A note room decrypts at bind, so
    # `Engram.Crypto.get_dek/1` has marked it `:sensitive`, which hides its
    # dictionary: `:proc_lib.get_label/1` answers `:undefined` here.
    assert Process.info(room, :label) == {:label, {CrdtRoom, :note}}
    assert WebSocketPoller.process_type(room) == "note_room"
  end

  test "an index room is labelled as an index room", %{user: user, vault: vault} do
    {:ok, room} = CrdtIndexRegistry.ensure_observed(user.id, vault.id)

    assert Process.info(room, :label) == {:label, {CrdtRoom, :index}}
    assert WebSocketPoller.process_type(room) == "index_room"
  end
end
