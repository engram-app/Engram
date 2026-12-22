defmodule Engram.Links.DeletedNamesTest do
  # The two reads behind "did another row take the old name since the rename"
  # (#3155): both on an existing index, both bounded. Not async: app env and
  # the plan's ANALYZE.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  @moduletag timeout: :timer.minutes(5)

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
    %{user: user, vault: vault}
  end

  defp mark(%{user: user, vault: vault}), do: Engram.Vaults.current_seq(user.id, vault.id)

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
      since = mark(ctx)
      row = deleted(unquote(make), user, vault, unquote(name))

      assert [{_hmac, id}] = Links.names_deleted_since(user, vault, unquote(kind), since)
      assert id == row.id

      later = mark(ctx)
      assert Links.names_deleted_since(user, vault, unquote(kind), later) == []
    end

    test "#{kind}: more rows than the limit is unknown, not a partial answer", ctx do
      %{user: user, vault: vault} = ctx
      since = mark(ctx)
      deleted(unquote(make), user, vault, "1" <> unquote(name))
      deleted(unquote(make), user, vault, "2" <> unquote(name))
      limit!(1)

      assert Links.names_deleted_since(user, vault, unquote(kind), since) == :unknown
    end
  end

  defp deleted(:deleted_note!, user, vault, path), do: deleted_note!(user, vault, path)

  defp deleted(:deleted_attachment!, user, vault, path),
    do: deleted_attachment!(user, vault, path)

  # `n` more tombstones of `row_id` in `vault` (and its owner), at seqs 1..n.
  defp copy_rows!(table, row_id, vault, n) do
    Repo.query!(
      """
      INSERT INTO #{table}
      SELECT (jsonb_populate_record(r, jsonb_build_object(
        'id', gen_random_uuid(), 'user_id', $4::uuid, 'vault_id', $2::uuid, 'seq', i,
        'folder_ref_id', NULL::uuid,
        'deleted_at', (now() at time zone 'utc') - make_interval(secs => i)))).*
      FROM #{table} AS r, generate_series(1, $3) AS i
      WHERE r.id = $1
      """,
      [Ecto.UUID.dump!(row_id), Ecto.UUID.dump!(vault.id), n, Ecto.UUID.dump!(vault.user_id)],
      timeout: :infinity
    )
  end

  defp person do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    {user, insert(:vault, user: user)}
  end

  # One `copy_rows!` per `{owner, size}`, then statistics as prod has them: a
  # generic plan costs `user_id = $n` and `vault_id = $n` as one of hundreds
  # (notes-generic-plan-mis-pick.md). ALTER and ANALYZE roll back.
  defp seed!(table, row_id, shape) do
    for {{_user, vault}, n} <- shape, do: copy_rows!(table, row_id, vault, n)

    for column <- ~w(user_id vault_id) do
      Repo.query!("ALTER TABLE #{table} ALTER COLUMN #{column} SET (n_distinct = 400)")
    end

    Repo.query!("ANALYZE #{table}")
  end

  # The recorded read as prod runs it (`engram_app` under RLS, custom and
  # generic plan): the seq index, in order, and never more rows than its limit.
  defp assert_capped_read(kind, table, {user, vault}, since_seq) do
    {_, queries} =
      QueryRecorder.record(fn -> Links.names_deleted_since(user, vault, kind, since_seq) end)

    # Sorts off for the read, and only for it (the plans below assume so).
    assert [["off", "off"], [_, _]] =
             for(
               %{sql: sql, params: params} <- queries,
               sql =~ "set_config('enable_sort'",
               do: params
             )

    assert [{sql, params}] =
             for(
               %{sql: sql, params: params} <- queries,
               sql =~ ~s(FROM "#{table}"),
               uniq: true,
               do: {sql, params}
             )

    for {mode, plan} <- QueryPlan.rls_plans(user.id, sql, params, sort: false) do
      note = "#{mode} since=#{since_seq}:\n#{plan}"
      assert plan =~ "#{table}_vault_id_seq_id_index", note
      refute plan =~ "Sort", note

      read =
        ~r/(?:on #{table} \w+ \(actual rows=|Rows Removed by Filter: )(\d+)/
        |> Regex.scan(plan)
        |> Enum.map(fn [_, n] -> String.to_integer(n) end)
        |> Enum.sum()

      assert read <= 1_001, note
    end
  end

  for {kind, table, make, name} <- [
        {:note, "notes", :deleted_note!, "seed.md"},
        {:attachment, "attachments", :deleted_attachment!, "seed.png"}
      ] do
    test "#{kind}: the read is capped when 21 users hold alike", ctx do
      %{user: user, vault: vault} = ctx
      row = deleted(unquote(make), user, vault, unquote(name))
      one = person()
      seed!(unquote(table), row.id, [{one, 1_500} | for(_ <- 1..20, do: {person(), 1_500})])

      for since <- [0, 1_300],
          do: assert_capped_read(unquote(kind), unquote(table), one, since)
    end

    test "#{kind}: the read is capped for one big user and for a small one", ctx do
      %{user: user, vault: vault} = ctx
      row = deleted(unquote(make), user, vault, unquote(name))
      big = person()
      [small | _] = smalls = for _ <- 1..20, do: person()
      seed!(unquote(table), row.id, [{big, 20_000} | Enum.map(smalls, &{&1, 5})])

      for since <- [0, 19_700],
          do: assert_capped_read(unquote(kind), unquote(table), big, since)

      assert_capped_read(unquote(kind), unquote(table), small, 0)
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
