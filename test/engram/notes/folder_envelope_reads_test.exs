defmodule Engram.Notes.FolderEnvelopeReadsTest do
  # T2d (Engram#3047, #2523 C7): no reader of a live note takes its folder
  # from the `folder_ciphertext` envelope, so T3 can stop writing it. A
  # note's folder is its path's (`Helpers.extract_folder/1`), and a folder
  # listing's is its `folder_ref_id` row's chain. Here the envelope does
  # not open: every read still places the note. A note with no envelope at
  # all: `Engram.Notes.FolderCopyTest`.
  use Engram.DataCase, async: false

  alias Engram.Fixtures
  alias Engram.Notes
  alias Engram.Repo

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put(u, v, path) do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => "# x"}, actor: "api")
    n
  end

  defp drop_envelope!(id) do
    Repo.query!(
      "UPDATE notes SET folder_ciphertext = decode(repeat('00', 40), 'hex') WHERE id = $1",
      [Ecto.UUID.dump!(id)]
    )
  end

  test "a keyed note whose folder envelope does not open reads, its folder from its path",
       %{user: u, vault: v} do
    n = put(u, v, "A/B/n.md")
    r = put(u, v, "r.md")
    drop_envelope!(n.id)
    drop_envelope!(r.id)

    assert {:ok, got} = Notes.get_note(u, v, "A/B/n.md")
    assert {got.id, got.path, got.folder} == {n.id, "A/B/n.md", "A/B"}

    assert {:ok, got} = Notes.get_note(u, v, "r.md")
    assert {got.id, got.path, got.folder} == {r.id, "r.md", ""}
  end

  test "implied folders come from the folder row chain, never the envelope",
       %{user: u, vault: v} do
    n = put(u, v, "A/B/n.md")
    drop_envelope!(n.id)

    # B's chain does not open (a cycle): the note's folder is not listed,
    # where the envelope fallback raised on an envelope that does not open.
    Repo.query!(
      "UPDATE folders SET parent_id = (SELECT folder_ref_id FROM notes WHERE id = $1) " <>
        "WHERE id = (SELECT parent_id FROM folders WHERE id = " <>
        "(SELECT folder_ref_id FROM notes WHERE id = $1))",
      [Ecto.UUID.dump!(n.id)]
    )

    assert {:ok, []} = Notes.list_folders_implied_by_notes(u, v)
  end
end
