defmodule Engram.NotesFolderRenameCryptoTest do
  @moduledoc """
  Folder rename crypto scope (#863). For AAD-bound rows (dek_version 2) the
  content AAD (`notes:content:<id>`) does not change on a rename, and a
  folder rename preserves the basename so the title cannot change either —
  only the path + folder envelopes need re-encryption. The old path
  re-encrypted EVERY column including the content blob: wasted AES-GCM plus
  a TOAST/WAL rewrite of the largest column on every note in the folder.

  Legacy v1 rows (empty AAD) still get the full rebind — the rename is
  their upgrade opportunity to AAD-bound encryption.
  """
  use Engram.DataCase, async: true

  alias Engram.Notes

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  test "rename does not rewrite content/tags ciphertext on AAD-bound rows", %{
    user: user,
    vault: vault
  } do
    {:ok, note} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "Old/a.md",
          "content" => "---\ntags: [keep]\n---\n# Heading\n\nbody"
        },
        actor: "api"
      )

    before = Engram.Fixtures.raw_note_row!(user, note.id)
    assert before.dek_version == Engram.Crypto.row_version_aad_bound()

    {:ok, _} = Notes.rename_folder(user, vault, "Old", "New")

    after_row = Engram.Fixtures.raw_note_row!(user, note.id)
    assert after_row.content_ciphertext == before.content_ciphertext
    assert after_row.tags_ciphertext == before.tags_ciphertext
    # The address DID move: the folder row the note points at has the new name.
    assert after_row.folder_ref_id == before.folder_ref_id
    Engram.Fixtures.assert_stored_at!(user, after_row, "New/a.md")

    # And the note still reads back fully intact at the new path.
    {:ok, read} = Notes.get_note(user, vault, "New/a.md")
    assert read.content =~ "body"
    assert read.title == "Heading"
    assert read.tags == ["keep"]
    assert read.folder == "New"
  end

  test "legacy v1 rows still get the full AAD rebind on rename", %{
    user: user,
    vault: vault
  } do
    # Hand-build a v1 (empty-AAD) row the way AadRebind tests do, then
    # rename its folder and expect a v2 row that reads back cleanly.
    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    {:ok, content_key} = Engram.Crypto.dek_content_hash_key(user)
    alias Engram.Crypto.Envelope

    content = "# Legacy\n\nold body"
    {content_ct, content_n} = Envelope.encrypt(content, dek)
    {title_ct, title_n} = Envelope.encrypt("Legacy", dek)
    {path_ct, path_n} = Envelope.encrypt("Old/legacy.md", dek)
    {folder_ct, folder_n} = Envelope.encrypt("Old", dek)
    {tags_ct, tags_n} = Envelope.encrypt(:erlang.term_to_binary([]), dek)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.insert_note_row!(
          %Notes.Note{
            id: Ecto.UUID.generate(),
            version: 1,
            seq: Engram.Vaults.next_seq!(vault.id),
            content_hash: Engram.Crypto.hmac_content_hash(content_key, content),
            mtime: 0.0,
            user_id: user.id,
            vault_id: vault.id,
            dek_version: 1,
            content_ciphertext: content_ct,
            content_nonce: content_n,
            title_ciphertext: title_ct,
            title_nonce: title_n,
            path_ciphertext: path_ct,
            path_nonce: path_n,
            path_hmac: Engram.Crypto.hmac_field(filter_key, "Old/legacy.md"),
            folder_ciphertext: folder_ct,
            folder_nonce: folder_n,
            folder_hmac: Engram.Crypto.hmac_field(filter_key, "Old"),
            tags_ciphertext: tags_ct,
            tags_nonce: tags_n,
            tags_hmac: []
          },
          folder: "Old"
        )
      end)

    {:ok, _} = Notes.rename_folder(user, vault, "Old", "New")

    {:ok, read} = Notes.get_note(user, vault, "New/legacy.md")
    assert read.content == content
    assert read.dek_version == Engram.Crypto.row_version_aad_bound()
  end

  # Pins the whole cascade write in one shot: a mixed folder (explicit + several
  # AAD-bound notes + a nested subfolder + a legacy v1 row) renames with every
  # row's content intact at its new path, old-path tombstones present, and ONE
  # shared seq across everything the op touched (#614).
  test "mixed-folder rename: explicit folders + v2 notes + nested + v1 all move intact", %{
    user: user,
    vault: vault
  } do
    import Ecto.Query

    {:ok, _marker} = Notes.create_folder_marker(user, vault, "Old")
    {:ok, _sub} = Notes.create_folder_marker(user, vault, "Old/Sub")

    {:ok, n1} =
      Notes.upsert_note(user, vault, %{"path" => "Old/a.md", "content" => "# A\nbody-a"},
        actor: "api"
      )

    {:ok, n2} =
      Notes.upsert_note(user, vault, %{"path" => "Old/b.md", "content" => "# B\nbody-b"},
        actor: "api"
      )

    {:ok, n3} =
      Notes.upsert_note(user, vault, %{"path" => "Old/Sub/c.md", "content" => "# C\nbody-c"},
        actor: "api"
      )

    # Legacy v1 row (empty AAD) — same fabrication as the test above.
    {:ok, dek} = Engram.Crypto.get_dek(user)
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    {:ok, content_key} = Engram.Crypto.dek_content_hash_key(user)
    alias Engram.Crypto.Envelope

    legacy_content = "# Legacy\n\nold body"
    {content_ct, content_n} = Envelope.encrypt(legacy_content, dek)
    {title_ct, title_n} = Envelope.encrypt("Legacy", dek)
    {path_ct, path_n} = Envelope.encrypt("Old/legacy.md", dek)
    {folder_ct, folder_n} = Envelope.encrypt("Old", dek)
    {tags_ct, tags_n} = Envelope.encrypt(:erlang.term_to_binary([]), dek)
    legacy_id = Ecto.UUID.generate()

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.insert_note_row!(
          %Notes.Note{
            id: legacy_id,
            version: 1,
            seq: Engram.Vaults.next_seq!(vault.id),
            content_hash: Engram.Crypto.hmac_content_hash(content_key, legacy_content),
            mtime: 0.0,
            user_id: user.id,
            vault_id: vault.id,
            dek_version: 1,
            content_ciphertext: content_ct,
            content_nonce: content_n,
            title_ciphertext: title_ct,
            title_nonce: title_n,
            path_ciphertext: path_ct,
            path_nonce: path_n,
            path_hmac: Engram.Crypto.hmac_field(filter_key, "Old/legacy.md"),
            folder_ciphertext: folder_ct,
            folder_nonce: folder_n,
            folder_hmac: Engram.Crypto.hmac_field(filter_key, "Old"),
            tags_ciphertext: tags_ct,
            tags_nonce: tags_n,
            tags_hmac: []
          },
          folder: "Old"
        )
      end)

    {:ok, count} = Notes.rename_folder(user, vault, "Old", "New")
    # The notes; the two folders have no marker row to count.
    assert count == 4
    # So their move is asserted on the folder rows.
    assert Engram.Fixtures.explicit_folders(user, vault) == ["New", "New/Sub"]

    for {path, content} <- [
          {"New/a.md", "# A\nbody-a"},
          {"New/b.md", "# B\nbody-b"},
          {"New/Sub/c.md", "# C\nbody-c"},
          {"New/legacy.md", legacy_content}
        ] do
      {:ok, read} = Notes.get_note(user, vault, path)
      assert read.content == content, "content mismatch at #{path}"
    end

    # Original ids survived as the live renamed rows.
    for {id, path} <- [{n1.id, "New/a.md"}, {n2.id, "New/b.md"}, {n3.id, "New/Sub/c.md"}] do
      {:ok, read} = Notes.get_note_by_id(user, vault, id)
      assert read.path == path
    end

    # Old paths are gone.
    for path <- ["Old/a.md", "Old/b.md", "Old/Sub/c.md", "Old/legacy.md"] do
      assert {:error, :not_found} = Notes.get_note(user, vault, path)
    end

    # Tombstones exist for each old note path; renamed rows + tombstones
    # share ONE seq.
    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(n in Notes.Note, where: n.vault_id == ^vault.id))
      end)

    tombstones = Enum.filter(rows, &(&1.deleted_at != nil))
    assert length(tombstones) == 4

    renamed = Enum.filter(rows, &(&1.id in [n1.id, n2.id, n3.id, legacy_id]))
    shared_seqs = (tombstones ++ renamed) |> Enum.map(& &1.seq) |> Enum.uniq()
    assert length(shared_seqs) == 1
  end
end
