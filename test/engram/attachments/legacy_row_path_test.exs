defmodule Engram.Attachments.LegacyRowPathTest do
  # A legacy (`dek_version` 1) attachment keeps one cipher format: a write of
  # its path seals it as the row's other envelopes are.
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Crypto, Fixtures, Folders, Notes, Repo, Vaults}
  alias Engram.Attachments.Attachment

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "V1", Ecto.UUID.generate())

    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => "A/x.png",
        "content_base64" => Base.encode64("x")
      })

    {:ok, dek} = Crypto.get_dek(user)
    {ct, nonce} = Crypto.Envelope.encrypt("A/x.png", dek, <<>>)

    # The old format: the path sealed with no binding, its name and folder
    # stamps re-anchored on the new nonce.
    Repo.query!(
      "UPDATE attachments SET path_ciphertext = $2, dek_version = 1, " <>
        "name_stamp = $3::bytea || substring(name_stamp from octet_length(path_nonce) + 1), " <>
        "folder_ref_stamp = CASE WHEN folder_ref_stamp = path_nonce THEN $3::bytea " <>
        "ELSE folder_ref_stamp END, path_nonce = $3 WHERE id = $1",
      [Ecto.UUID.dump!(att.id), ct, nonce]
    )

    assert paths(user, vault) == ["A/x.png"]
    %{user: user, vault: vault, id: att.id}
  end

  defp paths(user, vault) do
    {:ok, listed} = Attachments.list_attachments(user, vault)
    Enum.map(listed, & &1.path)
  end

  defp raw(user, id), do: Repo.with_tenant!(user.id, fn -> Repo.get!(Attachment, id) end)

  defp assert_one_format(user, id, path) do
    row = raw(user, id)
    assert row.dek_version == 1
    assert {:ok, %{path: ^path}} = Crypto.maybe_decrypt_attachment_fields(row, user)
  end

  test "move", %{user: user, vault: vault, id: id} do
    {:ok, _} = Attachments.move_attachment(user, vault, "A/x.png", "B/x.png")

    assert_one_format(user, id, "B/x.png")
    assert paths(user, vault) == ["B/x.png"]
  end

  test "folder rename, then delete under the new name", %{user: user, vault: vault, id: id} do
    {:ok, _} = Folders.rename(user, vault, "A", "B")
    assert paths(user, vault) == ["B/x.png"]

    :ok = Attachments.delete_attachment(user, vault, "B/x.png")
    assert_one_format(user, id, "B/x.png")
  end

  test "bulk folder move", %{user: user, vault: vault, id: id} do
    {:ok, _} = Attachments.move_folder_pairs(user, vault, [{"A/x.png", "C/x.png"}])

    assert_one_format(user, id, "C/x.png")
    assert paths(user, vault) == ["C/x.png"]
  end

  test "an upload at its old path after a folder move", %{user: user, vault: vault, id: id} do
    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "A/n.md", "content" => "n"}, actor: "test")

    # The folder row moves, the attachment keeps its old stored path.
    {:ok, 1} =
      Repo.with_tenant!(user.id, fn ->
        Notes.rename_folder_uncascaded(user, vault, "A", "B")
      end)

    assert_one_format(user, id, "A/x.png")
    assert paths(user, vault) == ["B/x.png"]

    {:ok, new} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => "A/x.png",
        "content_base64" => Base.encode64("new")
      })

    assert new.id != id
    assert_one_format(user, id, "B/x.png")
    assert Enum.sort(paths(user, vault)) == ["A/x.png", "B/x.png"]
  end
end
