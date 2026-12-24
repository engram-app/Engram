defmodule Engram.Notes.NoteFolderHashStopTest do
  # Release Q2: a note write never sets `notes.folder_hmac`, whatever the
  # `note_payload_stamps` ledger says and at the root too. Nothing at or
  # above the rollback floor reads a note's hash (a note's folder is its
  # `folder_ref_id`); a folder marker keeps its hash (its path identity, the
  # `notes_kind_shape_v5_check` needs it).
  use Engram.DataCase, async: false

  alias Engram.DataMigrations
  alias Engram.DataMigrations.NotePayloadStamps, as: Stamps
  alias Engram.Notes
  alias Engram.Repo

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp hash_at(id) do
    %{rows: [[h]]} =
      Repo.query!("SELECT folder_hmac FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)])

    h
  end

  defp note!(u, v, path) do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => path, "content" => "# T\n\nb"}, actor: "api")
    n
  end

  test "the stamps ledger is open in this test DB" do
    refute DataMigrations.done?(Stamps.name(), Stamps.version())
  end

  test "a create, a rename and a root note write no hash", %{user: u, vault: v} do
    n = note!(u, v, "A/n.md")
    assert hash_at(n.id) == nil

    {:ok, _} = Notes.rename_note(u, v, "A/n.md", "B/n.md")
    assert hash_at(n.id) == nil

    root = note!(u, v, "top.md")
    assert hash_at(root.id) == nil
  end

  test "a marker keeps its hash", %{user: u, vault: v} = ctx do
    :ok = Engram.Fixtures.marker_rows(ctx)
    {:ok, marker} = Notes.create_folder_marker(u, v, "M")
    assert is_binary(hash_at(marker.id))
  end
end
