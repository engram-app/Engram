defmodule Engram.Notes.CanvasKeylessPathTest do
  @moduledoc """
  A canvas with no stored path (prod's shape) is still read as a canvas by
  the readers that get the raw row: link extraction and the catch-up feed.
  Read as markdown its board projects as "".
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Crypto, Fixtures, KeylessNotes, Links, Notes, Repo, ServiceConfig, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtRegistry, CrdtUpdateLog}
  alias Engram.Workers.ExtractNoteLinks

  @board ~s({"nodes":[{"id":"n1","type":"text","text":"see [[Target]]","x":0,"y":0},) <>
           ~s({"id":"n2","type":"file","file":"Other.md","x":200,"y":0}],"edges":[]})

  setup do
    :ok = KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = ServiceConfig.put_override(:path_write_gate, true)
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "Canvas", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp write!(user, vault, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    assert %{path_ciphertext: nil, path_hmac: nil} = Fixtures.raw_note!(note.id)
    CrdtRegistry.terminate_room(note.id)
    note
  end

  # Another device's edit not yet checkpointed: one more row in the tail.
  defp add_card!(user, vault, note_id, card) do
    {:ok, state} = Crypto.decrypt_crdt_state(Fixtures.raw_note!(note_id), user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    board = Jason.decode!(CrdtBridge.project(doc, "Board.canvas"))
    before = Yex.encode_state_vector!(doc)
    json = Jason.encode!(%{board | "nodes" => board["nodes"] ++ [card]})
    :ok = CrdtBridge.ingest_for(doc, json, "Board.canvas")
    {:ok, update} = Yex.encode_state_as_update(doc, before)
    tail!(user, vault, note_id, update)
  end

  defp tail!(user, vault, note_id, update) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, note_id)

    Repo.insert!(
      %CrdtUpdateLog{
        note_id: note_id,
        user_id: user.id,
        vault_id: vault.id,
        update_ciphertext: ct,
        update_nonce: nonce,
        inserted_at: DateTime.utc_now()
      },
      skip_tenant_check: true
    )
  end

  defp linked(user, note_id),
    do: user |> Links.links_for_note(note_id) |> Enum.map(& &1.target_text)

  test "link extraction keeps a canvas's links", %{user: user, vault: vault} do
    write!(user, vault, "Target.md", "# t")
    canvas = write!(user, vault, "Board.canvas", @board)

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: canvas.id, user_id: user.id})

    assert "Target" in linked(user, canvas.id)
  end

  test "link extraction reads the tail of a canvas", %{user: user, vault: vault} do
    write!(user, vault, "Target.md", "# t")
    canvas = write!(user, vault, "Board.canvas", @board)
    card = %{"id" => "n3", "type" => "text", "text" => "[[Later]]", "x" => 0, "y" => 200}
    add_card!(user, vault, canvas.id, card)

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: canvas.id, user_id: user.id})

    assert Enum.sort(linked(user, canvas.id)) == ["Later", "Target"]
  end

  test "the catch-up feed serves a canvas's board with its tail",
       %{user: user, vault: vault} do
    canvas = write!(user, vault, "Board.canvas", @board)
    card = %{"id" => "n3", "type" => "text", "text" => "new", "x" => 0, "y" => 200}
    add_card!(user, vault, canvas.id, card)

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)

    assert [%{content: content}] = Enum.filter(changes, &(&1.id == canvas.id))
    assert Enum.map(Jason.decode!(content)["nodes"], & &1["id"]) == ["n1", "n2", "n3"]
  end

  # The row holds "" and no state: the whole board is in the tail.
  test "the catch-up feed does not serve a never checkpointed canvas as empty",
       %{user: user, vault: vault} do
    id = Ecto.UUID.generate()
    {:ok, _} = Notes.genesis_crdt_note(user, vault, id, "New.canvas")
    CrdtRegistry.terminate_room(id)
    assert %{path_ciphertext: nil, crdt_state_ciphertext: nil} = Fixtures.raw_note!(id)

    doc = Yex.Doc.new()
    :ok = CrdtBridge.ingest_for(doc, @board, "New.canvas")
    {:ok, update} = Yex.encode_state_as_update(doc)
    tail!(user, vault, id, update)

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)

    assert [%{content: content}] = Enum.filter(changes, &(&1.id == id))
    assert content != ""
    assert Enum.map(Jason.decode!(content)["nodes"], & &1["id"]) == ["n1", "n2"]
  end

  # Cost: the type comes from the row's own name, so a markdown note with no
  # tail is still read from its body alone (no state decrypt, no rebuild).
  test "extraction of a keyless markdown note does not read its CRDT state",
       %{user: user, vault: vault} do
    write!(user, vault, "Target.md", "# t")
    note = write!(user, vault, "S.md", "see [[Target]]")

    Fixtures.write_note_body!(note.id,
      crdt_state_ciphertext: :crypto.strong_rand_bytes(32),
      crdt_state_nonce: :crypto.strong_rand_bytes(12)
    )

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: note.id, user_id: user.id})
    assert linked(user, note.id) == ["Target"]
  end

  # A row the `name` backfill has not reached: a stored path, no name.
  test "extraction reads a stored path's type when the row has no name",
       %{user: user, vault: vault} do
    :ok = ServiceConfig.put_override(:path_write_gate, false)

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "S.md", "content" => "see [[Target]]"},
        actor: "api"
      )

    CrdtRegistry.terminate_room(note.id)

    Repo.query!(
      "UPDATE notes SET name_ciphertext = NULL, name_nonce = NULL, name_hmac = NULL, " <>
        "name_stamp = NULL WHERE id = $1",
      [Ecto.UUID.dump!(note.id)]
    )

    {:ok, state} = Crypto.decrypt_crdt_state(Fixtures.raw_note!(note.id), user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    before = Yex.encode_state_vector!(doc)
    :ok = CrdtBridge.ingest_for(doc, "see [[Target]] [[Later]]", "S.md")
    {:ok, update} = Yex.encode_state_as_update(doc, before)
    tail!(user, vault, note.id, update)

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: note.id, user_id: user.id})
    assert Enum.sort(linked(user, note.id)) == ["Later", "Target"]
  end

  # The folder chain does not resolve, so the page's decrypt derives no path.
  test "the catch-up feed rebuilds a canvas whose path does not derive",
       %{user: user, vault: vault} do
    canvas = write!(user, vault, "A/Board.canvas", @board)
    card = %{"id" => "n3", "type" => "text", "text" => "new", "x" => 0, "y" => 200}
    add_card!(user, vault, canvas.id, card)

    Repo.query!("UPDATE folders SET name_ciphertext = $2 WHERE vault_id = $1", [
      Ecto.UUID.dump!(vault.id),
      :crypto.strong_rand_bytes(32)
    ])

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)

    assert [%{content: content}] = Enum.filter(changes, &(&1.id == canvas.id))
    assert Enum.map(Jason.decode!(content)["nodes"], & &1["id"]) == ["n1", "n2", "n3"]
  end

  test "a note whose type does not read keeps its links and is served from its row",
       %{user: user, vault: vault} do
    write!(user, vault, "Target.md", "# t")
    canvas = write!(user, vault, "Board.canvas", @board)
    assert :ok = perform_job(ExtractNoteLinks, %{note_id: canvas.id, user_id: user.id})
    assert linked(user, canvas.id) == ["Target"]

    card = %{"id" => "n3", "type" => "text", "text" => "new", "x" => 0, "y" => 200}
    add_card!(user, vault, canvas.id, card)

    Repo.query!("UPDATE notes SET name_ciphertext = $2 WHERE id = $1", [
      Ecto.UUID.dump!(canvas.id),
      :crypto.strong_rand_bytes(32)
    ])

    assert {:error, _} = perform_job(ExtractNoteLinks, %{note_id: canvas.id, user_id: user.id})
    assert linked(user, canvas.id) == ["Target"]

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)
    assert [%{content: content}] = Enum.filter(changes, &(&1.id == canvas.id))
    assert Enum.map(Jason.decode!(content)["nodes"], & &1["id"]) == ["n1", "n2"]
  end

  # A plugin with no CRDT channel writes the feed's text over its file.
  test "the catch-up feed serves a canvas with no board as \"\", not blank board JSON",
       %{user: user, vault: vault} do
    id = Ecto.UUID.generate()
    {:ok, _} = Notes.genesis_crdt_note(user, vault, id, "New.canvas")
    CrdtRegistry.terminate_room(id)

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)

    assert [%{content: ""}] = Enum.filter(changes, &(&1.id == id))
  end
end
