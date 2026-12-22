defmodule Engram.Links.DeletedNamesTest do
  # The two reads behind "did another row take the old name since the rename"
  # (#3155): both on an existing index, both bounded. Not async: app env and
  # the plan's ANALYZE.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Attachments
  alias Engram.Links
  alias Engram.Links.Parser
  alias Engram.Notes
  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Workers.RewriteNoteLinks

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault, since: DateTime.utc_now()}
  end

  # A note read is by time, an attachment read by the vault's change seq.
  defp mark(:note, _ctx), do: DateTime.utc_now()

  defp mark(:attachment, %{user: user, vault: vault}),
    do: Engram.Vaults.current_seq(user.id, vault.id)

  defp deleted_note!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")

    :ok = Notes.delete_note(user, vault, path)
    note
  end

  defp deleted_attachment!(user, vault, path) do
    {:ok, attachment} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes"),
        "mtime" => 1.0
      })

    :ok = Attachments.delete_attachment(user, vault, path)
    attachment
  end

  defp limit!(n) do
    Application.put_env(:engram, :link_deleted_names_limit, n)
    on_exit(fn -> Application.delete_env(:engram, :link_deleted_names_limit) end)
  end

  for {kind, make, name} <- [
        {:note, :deleted_note!, "a.md"},
        {:attachment, :deleted_attachment!, "a.png"}
      ] do
    test "#{kind}: lists what was deleted since, and only that", ctx do
      %{user: user, vault: vault} = ctx
      since = mark(unquote(kind), ctx)
      row = deleted(unquote(make), user, vault, unquote(name))

      assert [{_hmac, id}] = Links.names_deleted_since(user, vault, unquote(kind), since)
      assert id == row.id

      later = mark(unquote(kind), ctx)
      assert Links.names_deleted_since(user, vault, unquote(kind), later) == []
    end

    test "#{kind}: more rows than the limit is unknown, not a partial answer", ctx do
      %{user: user, vault: vault} = ctx
      since = mark(unquote(kind), ctx)
      deleted(unquote(make), user, vault, "1" <> unquote(name))
      deleted(unquote(make), user, vault, "2" <> unquote(name))
      limit!(1)

      assert Links.names_deleted_since(user, vault, unquote(kind), since) == :unknown
    end
  end

  defp deleted(:deleted_note!, user, vault, path), do: deleted_note!(user, vault, path)

  defp deleted(:deleted_attachment!, user, vault, path),
    do: deleted_attachment!(user, vault, path)

  defp plan(queries, pattern, table) do
    assert [sql] = for(%{sql: sql} <- queries, sql =~ pattern, uniq: true, do: sql)
    QueryPlan.generic_plan(sql, analyze: [table], fresh: true)
  end

  # `n` more rows of the vault, copies of one attachment as tombstones. On an
  # empty table every vault_id index costs the same and the pick is arbitrary.
  defp seed_attachments!(user, vault, n) do
    row = deleted_attachment!(user, vault, "seed.png")

    Repo.query!(
      """
      INSERT INTO attachments
      SELECT (jsonb_populate_record(a, jsonb_build_object(
        'id', gen_random_uuid(), 'seq', a.seq + i))).*
      FROM attachments AS a, generate_series(1, $2) AS i
      WHERE a.id = $1
      """,
      [Ecto.UUID.dump!(row.id), n]
    )
  end

  test "each read is served by its index", ctx do
    %{user: user, vault: vault} = ctx
    seed_attachments!(user, vault, 3_000)

    for {kind, table, pattern, index} <- [
          {:note, "notes", ~r/FROM "notes"/, "notes_trashed_user_deleted_at"},
          {:attachment, "attachments", ~r/FROM "attachments"/,
           "attachments_vault_id_seq_id_index"}
        ] do
      since = mark(kind, ctx)

      {_, queries} =
        QueryRecorder.record(fn -> Links.names_deleted_since(user, vault, kind, since) end)

      plan = plan(queries, pattern, table)
      assert plan =~ index
      # The attachment read stops at its limit only if the index orders it.
      if kind == :attachment, do: refute(plan =~ "Sort")
    end
  end

  test "the job lookup reads only this vault's jobs, on the args index", ctx do
    %{user: user, vault: vault} = ctx

    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "x"}, actor: "api")

    {:ok, _} = Notes.rename_note(user, vault, "Old.md", "New.md")
    [job] = all_enqueued(worker: RewriteNoteLinks)

    {:ok, source} =
      Notes.upsert_note(user, vault, %{"path" => "Src.md", "content" => "[[Old]]"}, actor: "api")

    :ok = Links.replace_links(user, vault, source.id, Parser.extract("[[Old]]"))

    {_, queries} = QueryRecorder.record(fn -> perform_job(RewriteNoteLinks, job.args) end)

    sqls = for %{sql: sql} <- queries, sql =~ "jsonb_array_elements", uniq: true, do: sql
    assert sqls != []

    for sql <- sqls do
      assert QueryPlan.generic_plan(sql, analyze: ["oban_jobs"]) =~ "oban_jobs_args_index"
    end
  end
end
