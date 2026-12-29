defmodule Engram.Trash.EraseRaceTest do
  @moduledoc """
  A restore that commits while "delete forever" or "empty trash" is already
  under way wins: the erase waits on the restore's lock, sees a live row and
  leaves it whole. Real connections, since one transaction must wait on
  another's lock.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.Factory
  import Engram.RealConnections

  alias Engram.Attachments.Attachment
  alias Engram.{CheckpointInterleave, Repo, Storage}
  alias Engram.Notes.Note
  alias Engram.Trash.Erase

  @opts [skip_tenant_check: true]

  setup do
    checkout!()
    :ok = Storage.InMemory.ensure_table()
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    user_id = Ecto.UUID.generate()

    on_exit(fn ->
      checkout!()
      Repo.delete_all(from(a in Attachment, where: a.user_id == ^user_id), @opts)
      CheckpointInterleave.cleanup(user_id)
    end)

    user = insert(:user, id: user_id, email: "erase-race-#{user_id}@test.com")
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp minute_ago, do: DateTime.add(DateTime.utc_now(:second), -60, :second)

  defp erase(:item, user, vault, kind, id), do: Erase.item(user, vault, kind, id)

  defp erase(:empty, user, vault, _kind, _id) do
    deadline = System.monotonic_time(:millisecond) + 30_000
    Erase.empty(user, vault, DateTime.utc_now(:second), deadline)
  end

  # Runs the erase against a restore that holds its locks, and lets the restore
  # commit once the erase waits on it.
  defp race(how, user, vault, kind, id, restore) do
    test = self()

    erase =
      async(fn ->
        send(test, {:backend, backend_pid()})
        erase(how, user, vault, kind, id)
      end)

    assert_receive {:backend, backend}, 5_000
    await_backend_waiting(backend)
    release(restore)
    Task.await(erase, 15_000)
  end

  for {how, answer} <- [item: {:error, :not_found}, empty: :done] do
    @tag how: how, answer: answer
    test "#{how}: a note restored meanwhile keeps its content", ctx do
      %{user: user, vault: vault, how: how, answer: answer} = ctx
      note = insert(:note, user: user, vault: vault, deleted_at: minute_ago())
      body = Engram.Fixtures.raw_note!(note.id)

      restore =
        hold(fn ->
          Repo.update_all(
            from(n in Note, where: n.id == ^note.id),
            [set: [deleted_at: nil]],
            @opts
          )
        end)

      assert race(how, user, vault, :note, note.id, restore) == answer

      kept = Engram.Fixtures.raw_note!(note.id)
      assert is_nil(kept.deleted_at)
      assert kept.content_hash == body.content_hash and kept.content_hash not in [nil, ""]
      assert kept.content_ciphertext == body.content_ciphertext and kept.content_ciphertext
    end

    @tag how: how, answer: answer
    test "#{how}: a file restored meanwhile keeps its bytes", ctx do
      %{user: user, vault: vault, how: how, answer: answer} = ctx
      key = "#{user.id}/#{vault.id}/objects/#{Ecto.UUID.generate()}"
      {:ok, _} = Storage.adapter().put(key, "bytes", [])

      att =
        insert(:attachment, user: user, vault: vault, storage_key: key, deleted_at: minute_ago())

      # `Attachments.revive_tombstones/4`: the vault lock, then the row.
      restore =
        hold(
          fn ->
            Repo.query!("SELECT 1 FROM vaults WHERE id = $1 FOR NO KEY UPDATE", [
              Ecto.UUID.dump!(vault.id)
            ])
          end,
          fn ->
            Repo.update_all(
              from(a in Attachment, where: a.id == ^att.id),
              [set: [deleted_at: nil]],
              @opts
            )
          end
        )

      assert race(how, user, vault, :attachment, att.id, restore) == answer

      kept = Repo.get!(Attachment, att.id, @opts)
      assert is_nil(kept.deleted_at) and is_nil(kept.blob_gc_claimed_at)
      assert kept.storage_key == key
      assert {:ok, "bytes"} = Storage.adapter().get(key)
    end
  end

  # Restored and deleted again: the user confirmed the deletion they saw.
  test "a note deleted again meanwhile is not erased by the old confirm", ctx do
    %{user: user, vault: vault} = ctx
    note = insert(:note, user: user, vault: vault, deleted_at: minute_ago())

    again =
      hold(fn ->
        Repo.update_all(
          from(n in Note, where: n.id == ^note.id),
          [set: [deleted_at: DateTime.utc_now()]],
          @opts
        )
      end)

    assert race(:item, user, vault, :note, note.id, again) == {:error, :not_erased}
    assert Repo.get!(Note, note.id, @opts).content_hash == note.content_hash
  end
end
