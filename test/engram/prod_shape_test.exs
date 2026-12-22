defmodule Engram.ProdShapeTest do
  @moduledoc "The default test DB matches prod's schema shape (#3048)."
  use Engram.DataCase, async: true

  alias Engram.Notes.PathWrites

  test "PUBLIC holds nothing on schema public" do
    assert [[false, false]] =
             Repo.query!(
               "SELECT has_schema_privilege('public', 'public', 'USAGE'), " <>
                 "has_schema_privilege('public', 'public', 'CREATE')"
             ).rows
  end

  test "release P's and R5's drops have run" do
    assert [[0, nil]] =
             Repo.query!(
               "SELECT (SELECT count(*) FROM information_schema.columns " <>
                 "WHERE table_schema = 'public' AND table_name = 'notes' " <>
                 "AND column_name IN ('path_ci_hmac', 'path_ci_id', 'path_length', 'path_len')), " <>
                 "to_regclass('public.chunks')::text"
             ).rows

    assert PathWrites.contracted?()
  end

  test "a fixture note is stored as the writers store one, and reads back" do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    note = Engram.Fixtures.insert_note!(user, vault, %{"path" => "A/n.md"})

    assert %{rows: [[nil, true]]} =
             Repo.query!(
               "SELECT path_hmac, name_hmac IS NOT NULL FROM notes WHERE id = $1",
               [Ecto.UUID.dump!(note.id)]
             )

    assert {:ok, %{id: id, path: "A/n.md"}} = Engram.Notes.get_note(user, vault, "A/n.md")
    assert id == note.id
  end
end
