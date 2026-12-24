defmodule Engram.FixturesBulkTest do
  # `Fixtures.insert_built!/1` stands in for `insert_list/3` in the query-plan
  # guards, whose verdict turns on what the rows hold: a struct inserted in
  # bulk must leave the row, body row and index state `insert/2` leaves.
  use Engram.DataCase, async: true

  alias Engram.Fixtures

  # Every column of the one `table` row where `key = id`, less the ones the
  # two inserts cannot share.
  defp row(table, key, id, drop) do
    %{rows: [[row]]} =
      Repo.query!(
        "SELECT to_jsonb(t) - $2::text[] FROM #{table} t WHERE #{key} = $1",
        [Ecto.UUID.dump!(id), drop ++ ~w(created_at updated_at)]
      )

    row
  end

  setup do
    user = insert(:user)
    %{user: user, single: insert(:vault, user: user), bulk: insert(:vault, user: user)}
  end

  test "a note: same row, body row and index state, placed at its vault's root", ctx do
    built = build(:note, user: ctx.user, vault: ctx.bulk, embed_hash: "h")
    twin = insert(%{built | id: Ecto.UUID.generate(), vault: ctx.single})
    assert [id] = Fixtures.insert_built!([built])
    assert id == built.id

    for {table, key} <- [notes: "id", note_bodies: "note_id", note_index_state: "note_id"] do
      drop = [key, "vault_id", "folder_ref_id"]
      assert row(table, key, id, drop) == row(table, key, twin.id, drop), "#{table} differs"
    end

    assert %{"folder_ref_id" => root, "vault_id" => vault_id} = row("notes", "id", id, [])
    assert {root, vault_id} == {ctx.bulk.id, ctx.bulk.id}
  end

  test "an attachment: same row", ctx do
    built = build(:attachment, user: ctx.user, vault: ctx.bulk)
    twin = insert(%{built | id: Ecto.UUID.generate(), vault: ctx.single})
    assert [id] = Fixtures.insert_built!([built])
    drop = ~w(id vault_id)
    assert row("attachments", "id", id, drop) == row("attachments", "id", twin.id, drop)
  end

  test "tenants: each its own user and vault", _ctx do
    tenants = Fixtures.insert_tenants!(3)
    assert length(Enum.uniq_by(tenants, fn {u, _} -> u.id end)) == 3

    for {user, vault} <- tenants,
        do: assert(row("vaults", "id", vault.id, [])["user_id"] == user.id)
  end

  test "clones: each its own id and address, with the given columns set", ctx do
    {:ok, user} = Engram.Crypto.ensure_user_dek(ctx.user)
    note = Fixtures.insert_note!(user, ctx.bulk, %{path: "a.md"})
    assert [_, _, _] = Fixtures.clone_note!(note.id, 3)
    assert [_, _] = Fixtures.clone_note!(note.id, 2, %{"deleted_at" => "now", "seq" => 99})

    # A live row's address is its name, a tombstone's its stored path.
    counts = fn key, where ->
      %{rows: [row]} =
        Repo.query!(
          "SELECT count(DISTINCT id), count(DISTINCT #{key}) FROM notes " <>
            "WHERE vault_id = $1 AND #{where}",
          [Ecto.UUID.dump!(ctx.bulk.id)]
        )

      row
    end

    assert counts.("name_hmac", "deleted_at IS NULL") == [4, 4]
    assert counts.("path_hmac", "deleted_at IS NOT NULL AND seq = 99") == [2, 2]
  end
end
