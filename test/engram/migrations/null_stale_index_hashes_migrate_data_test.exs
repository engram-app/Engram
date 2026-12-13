defmodule Engram.Repo.Migrations.NullStaleIndexHashesMigrateDataTest do
  # async: false: the migration takes ACCESS EXCLUSIVE locks on notes/chunks.
  use Engram.DataCase, async: false

  alias Engram.Notes.Note
  alias Engram.Repo

  Engram.MigrationFile.load!("20261004120000_null_stale_index_hashes_migrate_data.exs")

  alias Engram.Repo.Migrations.NullStaleIndexHashesMigrateData, as: Migration

  setup do
    user = insert(:user)
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp stamped(user, vault, attrs) do
    insert(
      :note,
      Keyword.merge(
        [user: user, vault: vault, embed_hash: "h", dense_indexed_hash: "h", content_hash: "h"],
        attrs
      )
    )
  end

  # Raw SQL: the `Chunk` schema is gone (release R5). The migration under test
  # still reads `chunks`, which the test DB keeps (`:contract_floors` `:hold`).
  defp with_chunk(note) do
    Repo.query!(
      "INSERT INTO chunks (note_id, user_id, vault_id, position, char_start, char_end, " <>
        "qdrant_point_id) VALUES ($1, $2, $3, 0, 0, 1, $4)",
      Enum.map([note.id, note.user_id, note.vault_id, Ecto.UUID.generate()], &Ecto.UUID.dump!/1)
    )

    note
  end

  defp hashes(note) do
    Repo.one(
      from(n in Note, where: n.id == ^note.id, select: {n.embed_hash, n.dense_indexed_hash}),
      skip_tenant_check: true
    )
  end

  defp migrate, do: Enum.each(Migration.statements(), &Repo.query!/1)

  test "clears tombstones and chunkless live notes, keeps indexed ones", %{
    user: user,
    vault: vault
  } do
    tombstone = stamped(user, vault, deleted_at: DateTime.utc_now())
    resurrected = stamped(user, vault, [])
    indexed = user |> stamped(vault, []) |> with_chunk()

    migrate()

    assert hashes(tombstone) == {nil, nil}
    assert hashes(resurrected) == {nil, nil}
    assert hashes(indexed) == {"h", "h"}
  end

  test "refuses when chunks read empty but live notes are stamped", %{user: user, vault: vault} do
    # No chunk rows anywhere is what an RLS-filtered read looks like.
    stamped(user, vault, [])

    assert_raise Postgrex.Error, ~r/refusing a corpus-wide re-embed/, fn -> migrate() end
  end
end
