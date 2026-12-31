defmodule Engram.NotesWorkerFetchColumnsTest do
  # Guard: the worker note fetch does not read CRDT state.
  #
  # The SQL names the state inside a CASE that reads it only for a row whose
  # text is stored nowhere else (`Engram.Notes.BodyStamp`), so the guard is on
  # what a row that stores its text loads: nothing.
  #
  # `fetch_note_for_worker/1,2` feeds EmbedNote, RefreshKeywordVectors
  # and ExtractNoteLinks' legacy (no-tenant) path.
  # None of them reads `crdt_state_*`: embedding and keywords use the decrypted
  # facade, and the link worker's legacy path goes
  # through `authoritative_content/2`, which re-reads the row with its state
  # and tail. The state is about half a note's stored bytes in prod
  # (2026-10-20 audit). ExtractNoteLinks' tenant path keeps the full row
  # (`fetch_note_with_tail_for_worker/2`), since it resolves from that row.
  use Engram.DataCase, async: true

  alias Engram.Notes
  alias Engram.Notes.Note

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "W", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "A.md", "content" => "hello"}, actor: "api")

    %{user: user, note: note}
  end

  test "the tenant fetch loads no crdt_state", %{user: u, note: note} do
    assert {:ok, %Note{} = fetched} = Notes.fetch_note_for_worker(note.id, u.id)
    assert Engram.Fixtures.raw_note!(note.id).crdt_state_ciphertext, "precondition: has state"
    assert is_nil(fetched.crdt_state_ciphertext) and is_nil(fetched.crdt_state_nonce)

    assert fetched.id == note.id
    assert fetched.content_hash == note.content_hash
    assert {:ok, %{content: "hello"}} = Engram.Crypto.maybe_decrypt_note_fields(fetched, u)
  end

  test "the legacy fetch loads no crdt_state, and authoritative_content still resolves", %{
    user: u,
    note: note
  } do
    stored = Engram.Fixtures.raw_note!(note.id)
    assert stored.crdt_state_ciphertext, "precondition: the note has CRDT state"

    assert {:ok, %Note{} = fetched} = Notes.fetch_note_for_worker(note.id)
    assert is_nil(fetched.crdt_state_ciphertext) and is_nil(fetched.crdt_state_nonce)

    {:ok, decrypted} = Engram.Crypto.maybe_decrypt_note_fields(fetched, u)
    assert {:ok, "hello"} = Notes.authoritative_content(u, decrypted)
  end

  test "a soft-deleted note still discards", %{user: u, note: note} do
    :ok =
      Notes.delete_note(
        u,
        Repo.get!(Engram.Vaults.Vault, note.vault_id, skip_tenant_check: true),
        "A.md"
      )

    assert {:discard, _} = Notes.fetch_note_for_worker(note.id, u.id)
  end
end
