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

    # Observed, not just started: an unobserved room auto-exits, and a dead
    # pid has no label (`:proc_lib.get_label/1` answers `:undefined`).
    {:ok, room} = CrdtRegistry.ensure_observed(user.id, vault.id, note.id)

    assert :proc_lib.get_label(room) == {CrdtRoom, :note}, room_state(room)
    assert WebSocketPoller.process_type(room) == "note_room"
  end

  # Failure context: is the room alive, which process it is, and what its
  # dictionary holds (keys only).
  defp room_state(room) do
    info = Process.info(room, [:registered_name, :dictionary, :trap_exit, :current_function])

    keys = info && info |> Keyword.get(:dictionary, []) |> Keyword.keys()

    "room #{inspect(room)} alive=#{Process.alive?(room)} " <>
      "initial_call=#{inspect(info && get_in(info, [:dictionary, :"$initial_call"]))} " <>
      "trap_exit=#{inspect(info && info[:trap_exit])} " <>
      "current=#{inspect(info && info[:current_function])} keys=#{inspect(keys)}"
  end

  test "an index room is labelled as an index room", %{user: user, vault: vault} do
    {:ok, room} = CrdtIndexRegistry.ensure_observed(user.id, vault.id)

    assert :proc_lib.get_label(room) == {CrdtRoom, :index}
    assert WebSocketPoller.process_type(room) == "index_room"
  end
end
