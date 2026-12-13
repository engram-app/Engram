defmodule Engram.Notes.CrdtServerClientTest do
  @moduledoc """
  Every server write of a note (REST, MCP, web) mints its CRDT ops under ONE
  client id per note (`CrdtBridge.server_client_id/1`), not a fresh random id
  per write. A random id per write left a state-vector entry, a struct
  section and a delete-set entry per save that GC never reclaims (client-id
  accretion; prod had notes at 7x and 45x their content).
  """
  use Engram.DataCase, async: true

  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtUpdateLog, Note}

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "ServerClient", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  @body "Some steady note text that does not change much at all.\n" |> String.duplicate(17)

  defp text(i), do: "# Daily #{rem(i, 10)}\n" <> @body

  defp put(user, vault, path, content, extra \\ %{}) do
    {:ok, note} =
      Notes.upsert_note(user, vault, Map.merge(%{"path" => path, "content" => content}, extra),
        actor: "api"
      )

    note
  end

  defp stored_doc(user, note_id) do
    {:ok, {:ok, raw}} =
      Repo.with_tenant(user.id, fn -> {:ok, Engram.Fixtures.raw_note!(note_id)} end)

    {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    {doc, state}
  end

  defp server_clock(user, note_id) do
    {doc, _} = stored_doc(user, note_id)
    CrdtBridge.server_clock(doc, note_id)
  end

  test "sequential REST saves add no client id per save", %{user: user, vault: vault} do
    note = put(user, vault, "daily.md", text(0))

    clocks =
      for i <- 1..30 do
        _ = put(user, vault, "daily.md", text(i))
        server_clock(user, note.id)
      end

    {doc, state} = stored_doc(user, note.id)
    assert CrdtBridge.text_of(doc) == text(30)
    # The create starts the lineage under a random id, every save after it
    # continues the note's server id. On a random id per save this is 31.
    assert CrdtBridge.client_count(doc) <= 2
    assert byte_size(state) < 1.5 * byte_size(text(30))
    assert clocks == Enum.sort(clocks) and length(Enum.uniq(clocks)) == 30
  end

  test "read-modify-write appends continue the server id", %{user: user, vault: vault} do
    note = put(user, vault, "log.md", "# Log\n")

    for i <- 1..10 do
      assert {{:ok, _}, _} =
               Notes.rmw_note(user, vault, "log.md", &(&1 <> "line #{i}\n"), actor: "api")
    end

    {doc, _} = stored_doc(user, note.id)
    assert CrdtBridge.text_of(doc) == "# Log\n" <> Enum.map_join(1..10, &"line #{&1}\n")
    assert CrdtBridge.client_count(doc) <= 2
  end

  test "a device edit in the tail merges with a REST save, nothing lost or doubled",
       %{user: user, vault: vault} do
    note = put(user, vault, "shared.md", text(0))
    _ = put(user, vault, "shared.md", text(1))
    {_, base} = stored_doc(user, note.id)

    # A device appends a line through the room: a tail row under its own id.
    {:ok, device} = CrdtBridge.doc_from_state(base)
    sv = Yex.encode_state_vector!(device)
    t = Yex.Doc.get_text(device, CrdtBridge.text_name())
    Yex.Text.insert(t, Yex.Text.length(t), "DEVICE\n")
    {:ok, update} = Yex.encode_state_as_update(device, sv)
    insert_tail!(user, vault, note.id, update)

    # A REST writer that never saw the device line edits the title.
    updated = put(user, vault, "shared.md", text(2))

    assert updated.content == text(2) <> "DEVICE\n"
  end

  test "a nil snapshot (legacy or repaired row) starts a fresh lineage, then continues",
       %{user: user, vault: vault} do
    note = put(user, vault, "legacy.md", text(0))
    _ = put(user, vault, "legacy.md", text(1))

    Repo.with_tenant(user.id, fn ->
      {:ok,
       Engram.Fixtures.write_note_body!(note.id,
         crdt_state_ciphertext: nil,
         crdt_state_nonce: nil
       )}
    end)

    _ = put(user, vault, "legacy.md", text(2))
    # Nothing stored, so the server cannot know its id's clock: the write
    # takes a random id rather than restart the server id at clock 0.
    assert server_clock(user, note.id) == 0

    _ = put(user, vault, "legacy.md", text(3))
    _ = put(user, vault, "legacy.md", text(4))

    {doc, _} = stored_doc(user, note.id)
    assert CrdtBridge.text_of(doc) == text(4)
    assert CrdtBridge.client_count(doc) == 2
    assert CrdtBridge.server_clock(doc, note.id) > 0
  end

  test "a restore after a delete keeps the server clock moving forward",
       %{user: user, vault: vault} do
    note = put(user, vault, "Trash/z.md", text(0))
    for i <- 1..3, do: put(user, vault, "Trash/z.md", text(i))
    before_delete = server_clock(user, note.id)
    assert before_delete > 0

    :ok = Notes.delete_note(user, vault, "Trash/z.md")
    backdate_delete(note.id)

    restored = put(user, vault, "Trash/z.md", text(4), %{"id" => note.id})
    assert restored.id == note.id
    for i <- 5..6, do: put(user, vault, "Trash/z.md", text(i))

    {doc, _} = stored_doc(user, note.id)
    assert CrdtBridge.text_of(doc) == text(6)
    assert CrdtBridge.server_clock(doc, note.id) > before_delete
    assert CrdtBridge.client_count(doc) <= 2
  end

  test "a write merged into a stale caller doc is refused, the stored state kept",
       %{user: user, vault: vault} do
    note = put(user, vault, "stale.md", text(0))
    _ = put(user, vault, "stale.md", text(1))
    {_, older} = stored_doc(user, note.id)
    for i <- 2..3, do: put(user, vault, "stale.md", text(i))
    stored_clock = server_clock(user, note.id)

    # A read-modify-write whose doc was built from the OLDER snapshot: its
    # merge mints at server clocks the stored state already used. The floor
    # must come from the locked row (`stored_server_clock/3`), not the doc.
    {:ok, stale} = CrdtBridge.doc_from_state(older, note.id)
    assert CrdtBridge.server_clock(stale, note.id) < stored_clock

    result =
      Repo.with_tenant(user.id, fn ->
        {:ok, locked} = Notes.get_note_for_update(user, vault, "stale.md")

        Notes.upsert_note(user, vault, %{"path" => "stale.md", "content" => text(4)},
          actor: "api",
          locked_note: locked,
          merge_doc: stale
        )
      end)

    assert inspect(result) =~ "server_clock_regressed"
    {doc, _} = stored_doc(user, note.id)
    assert CrdtBridge.text_of(doc) == text(3)
    assert CrdtBridge.server_clock(doc, note.id) == stored_clock
  end

  defp insert_tail!(user, vault, note_id, update) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, note_id)

    Repo.with_tenant(user.id, fn ->
      Repo.insert_all(CrdtUpdateLog, [
        %{
          id: Ecto.UUID.generate(),
          note_id: note_id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        }
      ])
    end)
  end

  defp backdate_delete(note_id) do
    past = DateTime.add(DateTime.utc_now(), -120, :second)

    from(n in Note, where: n.id == ^note_id)
    |> Repo.update_all([set: [deleted_at: past]], skip_tenant_check: true)
  end
end
