defmodule Engram.Indexing.TrashedVectorsPlanTest do
  # A search in one vault reads that vault's trash, not the owner's whole pile.
  # As prod runs it: `engram_app` under RLS, on a custom plan (sent unnamed).
  #
  # async: false: `QueryPlan.fresh!/1` CLUSTERs the table.
  use Engram.DataCase, async: false

  alias Engram.{Fixtures, Notes, QueryPlan, QueryRecorder, Repo, ServiceConfig}
  alias Engram.Indexing.TrashedVectors

  # Many times the 21 rows the search wants, so a walk through either pile cannot
  # look bounded: the owner's trash elsewhere, and the vault's trash past its
  # wait (without it any index on the vault reads the same 21 rows).
  @pile 3_000
  # Most notes are live, as in prod. Without them half the table counts as
  # trashed inside the wait, and the planner expects 1,500 rows, not 21.
  @live 9_000

  defp trash!(user, vault, path, copies, hours) do
    at = DateTime.add(DateTime.utc_now(:second), -hours, :hour)
    attrs = %{"path" => path, "content" => "x"}
    {:ok, note} = Notes.upsert_note(user, vault, attrs, actor: "api")
    :ok = Notes.delete_note(user, vault, path)
    sql = "UPDATE notes SET deleted_at = $2 WHERE id = $1"
    %{num_rows: 1} = Repo.query!(sql, [Ecto.UUID.dump!(note.id), at])
    Fixtures.clone_note!(note.id, copies, %{"deleted_at" => at})
  end

  test "a newer pile in the owner's other vault is not read" do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    [vault, other] = for _ <- 1..2, do: insert(:vault, user: user)
    trash!(user, vault, "old.md", @pile, 48)
    trash!(user, vault, "n.md", 20, 5)
    trash!(user, other, "x.md", @pile, 1)
    attrs = %{"path" => "live.md", "content" => "x"}
    {:ok, live} = Notes.upsert_note(user, other, attrs, actor: "api")
    Fixtures.clone_note!(live.id, @live)
    QueryPlan.fresh!("notes")
    ServiceConfig.put_override(:trashed_vectors_keep_hours, 24)

    {ids, queries} =
      QueryRecorder.record(fn -> TrashedVectors.note_ids(user.id, [vault.id], 1_025) end)

    assert length(ids) == 21

    [{sql, params}] =
      for %{sql: sql, params: params} <- queries, sql =~ ~s(FROM "notes"), do: {sql, params}

    named = "SELECT 1 FROM pg_prepared_statements WHERE statement = $1"
    assert Repo.query!(named, [sql]).rows == [], "prepared by name:\n" <> sql

    plan = QueryPlan.rls_plans(user.id, sql, params).custom
    assert plan =~ "notes_trashed_vault_page", plan
    refute plan =~ "Rows Removed by Filter", plan
  end
end
