defmodule EngramWeb.CrdtCreateOnlyNewTest do
  # A client that did not hear whether its new note arrived sends the same
  # create again, `new: true`. That makes the note at most once: it never moves
  # one that was renamed since (a plain `crdt_create` is a rename) and never
  # revives one that was deleted, however long ago.
  use EngramWeb.ChannelCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.Note

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    on_exit(fn -> EngramWeb.RateLimiter.clear_buckets!() end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Vaults.register_vault(user, "OnlyNew", Ecto.UUID.generate())

    {:ok, _, socket} =
      subscribe_and_join(
        socket(EngramWeb.UserSocket, "user_#{user.id}", %{
          current_user: user,
          current_api_key: nil
        }),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{"crdt_proto" => 2}
      )

    Sandbox.allow(Repo, self(), socket.channel_pid)

    id = Ecto.UUID.generate()
    new = %{"doc_id" => id, "path" => "Untitled.md", "new" => true}
    ref = push(socket, "crdt_create", new)
    assert_reply ref, :ok, %{doc_id: ^id}

    %{user: user, vault: vault, socket: socket, id: id, new: new}
  end

  defp rows(vault) do
    from(n in Note, where: n.vault_id == ^vault.id and n.kind == "note")
    |> Repo.all(skip_tenant_check: true)
  end

  test "the same create twice makes one note", %{socket: socket, vault: vault, id: id, new: new} do
    ref = push(socket, "crdt_create", new)
    assert_reply ref, :ok, %{doc_id: ^id}
    assert [%Note{id: ^id, deleted_at: nil}] = rows(vault)
  end

  test "a note renamed since stays where it is", ctx do
    %{socket: socket, user: user, vault: vault, id: id, new: new} = ctx
    ref = push(socket, "crdt_create", %{"doc_id" => id, "path" => "Named.md"})
    assert_reply ref, :ok, %{doc_id: ^id}

    ref = push(socket, "crdt_create", new)
    assert_reply ref, :ok, %{doc_id: ^id}

    assert [%Note{id: ^id}] = rows(vault)
    assert {:ok, %Note{id: ^id}} = Notes.get_note(user, vault, "Named.md")
    assert {:error, :not_found} = Notes.get_note(user, vault, "Untitled.md")
  end

  for {label, age} <- [{"just now", 0}, {"a day ago", 86_400}] do
    test "a note deleted #{label} stays deleted", ctx do
      %{socket: socket, user: user, vault: vault, id: id, new: new} = ctx
      :ok = Notes.delete_note(user, vault, "Untitled.md")
      at = DateTime.add(DateTime.utc_now(), -unquote(age), :second)

      {1, _} =
        from(n in Note, where: n.id == ^id)
        |> Repo.update_all([set: [deleted_at: at]], skip_tenant_check: true)

      ref = push(socket, "crdt_create", new)
      assert_reply ref, :error, %{reason: "recently_deleted"}
      assert [%Note{id: ^id, deleted_at: %DateTime{}}] = rows(vault)
    end
  end
end
