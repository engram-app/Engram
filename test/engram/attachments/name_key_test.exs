defmodule Engram.Attachments.NameKeyTest do
  # The `attachments_set_name_key` trigger, and the manifest's attachment
  # overlay (`Location.listing/3`).
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Notes, Repo}
  alias Engram.Attachments.Location

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)

    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "A/n.md", "content" => "n"}, actor: "api")

    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => "A/x.png",
        "content_base64" => Base.encode64("bytes")
      })

    %{user: user, vault: vault, att: att}
  end

  defp key(id),
    do: Repo.query!("SELECT name_key FROM attachments WHERE id = $1", [Ecto.UUID.dump!(id)]).rows

  test "a stale folder reference clears the key", %{att: att} do
    # Keyed by the trigger at the write, or "cleared" below proves nothing.
    assert [[k]] = key(att.id)
    assert is_binary(k)

    Repo.query!("UPDATE attachments SET folder_ref_stamp = NULL WHERE id = $1", [
      Ecto.UUID.dump!(att.id)
    ])

    assert [[nil]] = key(att.id)
  end

  test "the manifest overlay serves the shown path and the move's seq", %{user: u, vault: v} do
    assert {%{}, %{}} == Location.listing(u, v.id)

    {:ok, {:ok, 1}} =
      Repo.with_tenant(u.id, fn -> Notes.rename_folder_uncascaded(u, v, "A", "B") end)

    {paths, seqs} = Location.listing(u, v.id)
    assert Map.values(paths) == ["B/x.png"]
    assert [seq] = Map.values(seqs)
    assert seq > 0
  end
end
