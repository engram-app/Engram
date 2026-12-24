defmodule EngramWeb.CrdtCreateResurrectTakenTest do
  # A crdt_create that revives a tombstoned id onto a target another live note
  # holds is refused exactly as a taken create is, never a crashed channel.
  # The unique violation used to abort the tenant transaction, so the next
  # statement raised 25P02 instead.
  #
  # The holder is a stale NAME key (`notes_name_live`), the production race
  # shape: `shown_check/5` probes only the path key and cannot see it, so the
  # refusal must come from `move_note`'s write itself, under its savepoint.
  use EngramWeb.ChannelCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.Note

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    on_exit(fn -> EngramWeb.RateLimiter.clear_buckets!() end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Vaults.register_vault(user, "ResurrectTaken", Ecto.UUID.generate())
    %{user: user, vault: vault, a: tombstone!(user, vault, "P.md")}
  end

  # Note A, deleted at `path` and aged past the delete-wins window, so a
  # revive is a resurrect, not a `recently_deleted` refusal.
  defp tombstone!(user, vault, path) do
    {:ok, a} = Notes.upsert_note(user, vault, %{"path" => path, "content" => "a"}, actor: "api")
    :ok = Notes.delete_note(user, vault, path)
    aged = DateTime.add(DateTime.utc_now(), -3600, :second)

    {1, _} =
      from(n in Note, where: n.id == ^a.id)
      |> Repo.update_all([set: [deleted_at: aged]], skip_tenant_check: true)

    a
  end

  # `caps?`: a client that declared `caps=name_taken` (2722) gets the
  # terminal reply; an older one gets today's. Both must refuse cleanly.
  defp join!(user, vault, caps?) do
    assigns = %{current_user: user, current_api_key: nil, name_taken_terminal: caps?}

    {:ok, _, socket} =
      subscribe_and_join(
        socket(EngramWeb.UserSocket, "user_#{user.id}", assigns),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{"crdt_proto" => 2}
      )

    Sandbox.allow(Repo, self(), socket.channel_pid)
    socket
  end

  for {label, caps?, want} <- [
        {"an old client gets create_failed", false, "create_failed"},
        {"a caps=name_taken client gets id_conflict", true, "id_conflict"}
      ] do
    test "reviving A onto a name live note B holds: #{label}", %{user: user, vault: vault, a: a} do
      {:ok, b} =
        Notes.upsert_note(user, vault, %{"path" => "F/b.md", "content" => "b"}, actor: "api")

      Engram.Fixtures.stale_name_holder!(user, vault, b, "F/x.md")

      socket = join!(user, vault, unquote(caps?))

      log =
        capture_log(fn ->
          ref = push(socket, "crdt_create", %{"doc_id" => a.id, "path" => "F/x.md"})
          assert_reply ref, :error, %{reason: unquote(want)}
        end)

      # The write ran and the index refused it, not the keyed-holder pre-check.
      assert log =~ "notes_name_live"
      refute log =~ "keyed_holder"
      refute log =~ "25P02"

      # The channel survived, B still holds its row and A stays deleted.
      assert Process.alive?(socket.channel_pid)
      # By id: its stale name key is what no path lookup finds.
      assert {:ok, %{path: "F/b.md"}} = Notes.get_note_by_id(user, vault, b.id)
      assert Repo.get!(Note, a.id, skip_tenant_check: true).deleted_at
    end
  end

  test "reviving A onto a FREE path still resurrects it", %{user: user, vault: vault, a: a} do
    socket = join!(user, vault, false)
    ref = push(socket, "crdt_create", %{"doc_id" => a.id, "path" => "Free.md"})
    assert_reply ref, :ok, %{doc_id: doc_id}
    assert doc_id == a.id

    assert {:ok, %{id: ^doc_id}} = Notes.get_note(user, vault, "Free.md")
    refute Repo.get!(Note, a.id, skip_tenant_check: true).deleted_at
  end
end
