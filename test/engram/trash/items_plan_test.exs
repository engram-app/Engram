defmodule Engram.Trash.ItemsPlanTest do
  # A Trash page reads the vault's own trash and nothing else (Engram#3347).
  # Before `notes_trashed_vault_page` and `attachments_trashed_vault_page`, a
  # notes page walked the owner's trash in every vault and an attachments page
  # could walk the whole table's, throwing away each row of another vault.
  # As prod runs it: `engram_app` under RLS, and only ever on a custom plan
  # (the statement is sent unnamed: a generic plan picked the old indexes
  # here).
  #
  # async: false: `QueryPlan.fresh!/1` CLUSTERs the tables.
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Fixtures, Notes, QueryPlan, QueryRecorder, Repo}
  alias Engram.Trash.Items

  # Many times a page's rows, so a walk through them cannot look like a page.
  @elsewhere 3_000

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp ago(days), do: DateTime.add(DateTime.utc_now(:second), -days, :day)

  defp trash_note!(user, vault, path, at) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")

    :ok = Notes.delete_note(user, vault, path)
    set_deleted_at!("notes", note.id, at)
    note
  end

  defp trash_att!(user, vault, path, at) do
    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("x")
      })

    :ok = Attachments.delete_attachment(user, vault, path, op_id: Ecto.UUID.generate())
    set_deleted_at!("attachments", att.id, at)
    att
  end

  defp set_deleted_at!(table, id, at) do
    %{num_rows: 1} =
      Repo.query!("UPDATE #{table} SET deleted_at = $2 WHERE id = $1", [Ecto.UUID.dump!(id), at])
  end

  defp clone_att!(id, n, at) do
    %{num_rows: ^n} =
      Repo.query!(
        """
        INSERT INTO attachments
        SELECT c.* FROM attachments r, generate_series(1, $2::int) g,
          LATERAL jsonb_populate_record(r, jsonb_build_object('id', uuidv7(),
            'path_hmac', '\\x' || encode(sha256(convert_to(g::text || r.id::text, 'UTF8')), 'hex'),
            'deleted_at', $3::timestamp)) c
        WHERE r.id = $1
        """,
        [Ecto.UUID.dump!(id), n, DateTime.to_naive(at)]
      )
  end

  # The page and the plan of the statement `list/3` sends for `table`.
  defp plan(user, vault, table, opts) do
    {{:ok, page}, queries} = QueryRecorder.record(fn -> Items.list(user, vault, opts) end)

    [{sql, params}] =
      for %{sql: sql, params: params} <- queries,
          sql =~ ~s(FROM "#{table}") and sql =~ "ORDER BY",
          do: {sql, params}

    named = "SELECT 1 FROM pg_prepared_statements WHERE statement = $1"
    assert Repo.query!(named, [sql]).rows == [], "prepared by name:\n" <> sql

    {page, QueryPlan.rls_plans(user.id, sql, params).custom}
  end

  defp assert_page_bound!(plan, index) do
    assert plan =~ index, plan
    refute plan =~ "Rows Removed by Filter", plan
    refute plan =~ "Sort", plan
    assert QueryPlan.buffers(plan) < 20, plan
  end

  test "notes: a newer pile in the user's other vault is not read", ctx do
    %{user: user, vault: vault} = ctx
    mine = trash_note!(user, vault, "n.md", ago(5))
    Fixtures.clone_note!(mine.id, 500, %{"deleted_at" => ago(5)})
    other = trash_note!(user, insert(:vault, user: user), "x.md", ago(1))
    Fixtures.clone_note!(other.id, @elsewhere, %{"deleted_at" => ago(1)})
    QueryPlan.fresh!("notes")

    {page, plan} = plan(user, vault, "notes", limit: 2)
    assert [_, _] = page.items
    assert_page_bound!(plan, "notes_trashed_vault_page")

    {next, plan} = plan(user, vault, "notes", limit: 2, cursor: page.next_cursor)
    assert [_, _] = next.items
    assert_page_bound!(plan, "notes_trashed_vault_page")
  end

  test "attachments: newer trash elsewhere in the table is not read", ctx do
    %{user: user, vault: vault} = ctx
    mine = trash_att!(user, vault, "a.png", ago(5))
    clone_att!(mine.id, 500, ago(5))
    {:ok, stranger} = Fixtures.user_with_dek_fixture()
    other = trash_att!(stranger, insert(:vault, user: stranger), "x.png", ago(1))
    clone_att!(other.id, @elsewhere, ago(1))
    QueryPlan.fresh!("attachments")

    {page, plan} = plan(user, vault, "attachments", limit: 2)
    assert [_, _] = page.items
    assert_page_bound!(plan, "attachments_trashed_vault_page")

    {next, plan} = plan(user, vault, "attachments", limit: 2, cursor: page.next_cursor)
    assert [_, _] = next.items
    assert_page_bound!(plan, "attachments_trashed_vault_page")
  end
end
