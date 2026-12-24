defmodule Engram.Test.KeyedPathsTest do
  # `Engram.Fixtures.keyed_paths!/0` builds indexes inside the test's
  # transaction. A `notes` heap that still holds a broken HOT chain (rows an
  # earlier suite committed and updated) makes Postgres mark each of them
  # `pg_index.indcheckxmin`: the planner ignores the index until that
  # transaction is over, so a plan test read whatever index was left.
  use Engram.DataCase, async: false

  alias Engram.QueryPlan
  alias Engram.Repo

  setup do
    user = insert(:user)
    vault = insert(:vault, user: user)
    Engram.Fixtures.insert_built!(build_list(300, :note, user: user, vault: vault))

    # A HOT update: no index covers the column.
    Repo.query!("ALTER TABLE notes ADD COLUMN hot_probe int")
    Repo.query!("UPDATE notes SET hot_probe = 1")
    Repo.query!("CREATE UNIQUE INDEX hot_probe_index ON notes (id, hot_probe)")
    assert "hot_probe_index" in unusable(), "the heap holds no broken HOT chain"
    Repo.query!("DROP INDEX hot_probe_index")

    :ok = Engram.Fixtures.keyed_paths!()
    %{vault: vault}
  end

  defp unusable do
    Repo.query!(
      "SELECT indexrelid::regclass::text FROM pg_index " <>
        "WHERE indrelid = 'notes'::regclass AND indcheckxmin"
    ).rows
    |> List.flatten()
  end

  test "every restored index is usable in the test's transaction" do
    assert unusable() == []
  end

  test "the prod-shape check refuses a database on this shape" do
    assert_raise RuntimeError, ~r/still there: .*notes_path_live/, fn ->
      Engram.ProdShape.assert_applied!(Repo)
    end
  end

  test "a lookup by path reads the restored unique index", %{vault: vault} do
    QueryPlan.fresh!("notes")
    assert unusable() == []

    plan =
      Repo.query!(
        "EXPLAIN SELECT id FROM notes WHERE vault_id = $1 AND path_id = $2 " <>
          "AND deleted_at IS NULL AND NOT is_folder",
        [Ecto.UUID.dump!(vault.id), Ecto.UUID.bingenerate()]
      ).rows
      |> Enum.join("\n")

    assert plan =~ "notes_path_live", plan
  end
end
