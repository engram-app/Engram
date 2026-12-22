defmodule Engram.Notes.DriftedBodyInterleaveTest do
  @moduledoc """
  Two saves of one drifted note at the same time make ONE history copy
  (`Engram.Notes.DriftedBody`). Real connections, as
  `Engram.CheckpointInterleave` explains.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.Factory

  alias Engram.{CheckpointInterleave, Crypto, Notes, Repo}
  alias Engram.Notes.{CrdtBridge, CrdtCheckpoint, CrdtRegistry, Revision, Revisions}

  @text "hello\n"
  @drifted "---\nlost: 1\n---\nhello\n"

  setup do
    prev = Application.fetch_env(:engram, :history_recording)
    Application.put_env(:engram, :history_recording, false)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:engram, :history_recording, v)
        :error -> Application.delete_env(:engram, :history_recording)
      end
    end)

    CheckpointInterleave.checkout_real!()
    user_id = Ecto.UUID.generate()
    on_exit(fn -> CheckpointInterleave.cleanup(user_id) end)
    user = insert(:user, id: user_id, email: "drift-#{user_id}@test.com")
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Drift", Ecto.UUID.generate())

    %{user: user, vault: vault, id: drifted!(user, vault, "a.md")}
  end

  # A note whose stored body alone holds a property.
  defp drifted!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => @text}, actor: "api")

    CrdtRegistry.terminate_room(note.id)
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: @drifted}, user, note.id)
    {:ok, key} = Crypto.dek_content_hash_key(user)

    Engram.Fixtures.write_note_body!(note.id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )

    Repo.update_all(
      from(n in Notes.Note, where: n.id == ^note.id),
      [set: [content_hash: Crypto.hmac_content_hash(key, @drifted)]],
      skip_tenant_check: true
    )

    note.id
  end

  # `other` commits while a checkpoint that read the drifted row is parked, at
  # `:body_judged` after it also found the row drifted.
  defp race(%{user: user, vault: vault, id: id}, other, point \\ :after_row_read) do
    {:ok, state} = Crypto.decrypt_crdt_state(Engram.Fixtures.raw_note!(id), user)
    on_exit(CheckpointInterleave.arm(point))

    save = fn ->
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      Yex.Text.insert(Yex.Doc.get_text(doc, "content"), 0, "typed ")
      CrdtCheckpoint.checkpoint(user.id, vault.id, id, doc)
    end

    parked =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()
        save.()
      end)

    pid = CheckpointInterleave.await_parked(point, parked.pid)
    other.(save)
    CheckpointInterleave.release(point, pid)
    Task.await(parked, 15_000)
    save.()
    copies(user, id)
  end

  defp copies(user, id) do
    {:ok, revs} =
      Repo.with_tenant(user.id, fn -> Repo.all(from(r in Revision, where: r.note_id == ^id)) end)

    for rev <- revs, do: elem(Revisions.decrypt_pending(rev, user), 1)
  end

  test "a checkpoint against a checkpoint", ctx do
    assert race(ctx, & &1.()) == [@drifted]
  end

  test "a checkpoint against an MCP edit", %{user: user, vault: vault} = ctx do
    edit = fn _save ->
      assert {{:ok, _}, _} =
               Notes.rmw_note(user, vault, "a.md", fn _ -> "new\n" end, actor: "mcp")
    end

    assert race(ctx, edit) == [@drifted]
  end

  # Both saw the drift before either wrote: only the queue on the vault's seq
  # lock and the search by hash keep it to one copy.
  test "two saves that both judged the body drifted", %{user: user, vault: vault} = ctx do
    assert race(ctx, & &1.(), :body_judged) == [@drifted]

    ctx = %{ctx | id: drifted!(user, vault, "b.md")}

    edit = fn _save ->
      assert {{:ok, _}, _} =
               Notes.rmw_note(user, vault, "b.md", fn _ -> "new\n" end, actor: "mcp")
    end

    assert race(ctx, edit, :body_judged) == [@drifted]
  end

  # The rotation looked for copies before this save, already past its own gate,
  # made one: that copy would stay under the old key.
  test "a save that a key rotation overtook makes no copy", %{user: user, vault: vault} = ctx do
    set_lock = fn at ->
      Repo.update_all(
        from(u in Engram.Accounts.User, where: u.id == ^user.id),
        [set: [dek_rotation_locked_at: at]],
        skip_tenant_check: true
      )

      Engram.Accounts.evict_user(user.id)
    end

    assert race(ctx, fn _save -> set_lock.(DateTime.utc_now(:microsecond)) end, :body_judged) ==
             []

    {:ok, note} = Crypto.decrypt_note_fields_stored(Engram.Fixtures.raw_note!(ctx.id), user)
    assert note.content == @drifted

    set_lock.(nil)
    write = fn _ -> "new\n" end
    assert {{:ok, _}, _} = Notes.rmw_note(user, vault, "a.md", write, actor: "mcp")
    assert copies(user, ctx.id) == [@drifted]
  end

  # A plugin's rename: the old path is deleted, the id comes back at another.
  test "a checkpoint against a move by id with new text", %{user: user, vault: vault} do
    for point <- [:after_row_read, :body_judged] do
      id = drifted!(user, vault, "#{point}.md")

      move = fn _save ->
        :ok = Notes.delete_note(user, vault, "#{point}.md")
        moved = %{"id" => id, "path" => "moved-#{point}.md", "content" => "new\n"}
        assert {:ok, _} = Notes.upsert_note(user, vault, moved, actor: "api")
      end

      assert race(%{user: user, vault: vault, id: id}, move, point) == [@drifted], "#{point}"
    end
  end

  test "a checkpoint against a rename and a folder rename", %{user: user, vault: vault} = ctx do
    rename = fn _save ->
      {:ok, _} = Notes.rename_note(user, vault, "a.md", "F/b.md")
      {:ok, _} = Notes.rename_folder(user, vault, "F", "G")
    end

    assert race(ctx, rename) == [@drifted]
  end
end
