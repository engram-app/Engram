defmodule Engram.Workers.BudgetSweepPlanTest do
  # Guard: the index points budget sweep's per-note rows, and the exact
  # point count, read each note's `chunk_points` rows by
  # `(note_id, position)`, never a per-user aggregate joined back to notes.
  #
  # Prod 0.107.0 (2026-12-05, the 39,544-note tenant, fresh stats): the
  # sweep's per-note read planned as a Nested Loop with
  # `Join Filter: (s.note_id = n.id)` over a materialized per-user
  # `chunk_points` aggregate, against `notes` bounded only by the RLS
  # policy (no `user_id` predicate in the statement). The planner guessed
  # 108 notes for the tenant, so it was about 10^9 comparisons. A per-note
  # LATERAL count is linear in the rows whatever the planner estimates.
  #
  # Planned the way prod runs it: the statement the sweep really sends
  # (recorded), as `engram_app` under FORCE RLS with `app.current_tenant`
  # set, plain EXPLAIN, custom and forced generic plans, seq and bitmap
  # scans off (`QueryPlan.rls_plans/4`): what is left shows which index can
  # serve each read, and whether it is keyed on the outer note.
  #
  # `async: false`: ledgers and caches are node-wide.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Engram.DataMigrations
  alias Engram.DataMigrations.IndexVersions
  alias Engram.Indexing
  alias Engram.Notes.Note
  alias Engram.Parsers.Markdown
  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Workers.ReconcileEmbeddings

  @moduletag timeout: 180_000

  @users 4
  @notes 40
  @rows 3

  setup do
    bypass = Bypass.open()
    Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    # A green collection: the budget sweep pauses on red or unreachable.
    Bypass.stub(bypass, :any, :any, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": {"status": "green"}}))
    end)

    DataMigrations.reset_cache()
    :ok = DataMigrations.mark_done(IndexVersions.name(), 1)

    on_exit(fn -> DataMigrations.reset_cache() end)

    [user | _] = users = for _ <- 1..@users, do: seed_user()

    # Over a lowered points cap, so the sweep reads the user's notes.
    insert(:user_limit_override, user: user, key: "index_points_cap", value: %{"v" => 20})
    Engram.Billing.OverrideCache.evict(user.id)

    Repo.query!("ANALYZE notes")
    Repo.query!("ANALYZE chunk_points")

    %{user: user, users: users}
  end

  defp seed_user do
    user = insert(:user)
    vault = insert(:vault, user: user)
    notes = insert_list(@notes, :note, user: user, vault: vault)
    ids = Enum.map(notes, & &1.id)

    Repo.update_all(
      from(n in Note,
        where: n.id in ^ids,
        update: [set: [embed_hash: n.content_hash, dense_indexed_hash: n.content_hash]]
      ),
      [
        set: [
          chunker_version: Markdown.chunker_version(),
          keyword_version: Engram.KeywordIndex.version()
        ]
      ],
      skip_tenant_check: true
    )

    Repo.query!(
      """
      INSERT INTO chunk_points
        (point_id, note_id, user_id, position, char_start, char_end, token_count, context_hmac)
      SELECT gen_random_uuid(), n, $2, g, 0, 1, 1, 'h'
      FROM unnest($1::uuid[]) n, generate_series(0, $3 - 1) g
      """,
      [Enum.map(ids, &Ecto.UUID.dump!/1), Ecto.UUID.dump!(user.id), @rows]
    )

    # As every chunk writer does.
    _ = Engram.Indexing.ChunkRows.recount!(ids)

    user
  end

  # The last statement `fun` sent that reads `chunk_points` and matches `pattern`.
  defp recorded(fun, pattern) do
    {_, queries} = QueryRecorder.record(fun)
    me = self()

    queries
    |> Enum.filter(&(&1.pid == me and &1.sql =~ ~s(FROM "chunk_points") and &1.sql =~ pattern))
    |> List.last() || flunk("no chunk_points statement matched #{inspect(pattern)}")
  end

  # Either `(note_id, position)` index serves a per-note read: SQL phase 2
  # T1a (spec A3) adds `chunk_points_note_position_cover`, the same unique
  # key with `user_id`, `token_count` and `char_end` included, and T2 drops
  # `chunk_points_note_id_position_index`.
  @per_note_index ~r/Index (Only )?Scan using chunk_points_note_(id_position_index|position_cover)/

  # Every `chunk_points` scan is an index scan keyed on the outer note's id,
  # and nothing joins a per-note aggregate back to notes by a filter.
  defp assert_per_note!(plan, sql) do
    scans = Regex.scan(~r/[^\n]*Scan[^\n]* on chunk_points[^\n]*\n(?:[^\n]*\n)?/, plan <> "\n")
    diag = "\n#{plan}\n\n#{sql}"

    assert scans != [], "no chunk_points scan:" <> diag

    for [scan] <- scans do
      assert scan =~ @per_note_index,
             "chunk_points not read by (note_id, position):" <> diag

      assert scan =~ ~r/Index Cond: \(note_id = \w+\.id\)/,
             "chunk_points not driven per note:" <> diag
    end

    refute plan =~ ~r/Join Filter: \(\w+\.note_id = \w+\.id\)/,
           "a per-user aggregate joined to notes by a Join Filter:" <> diag

    refute plan =~ ~r/Group Key: \w+\.note_id/, "a per-note GROUP BY aggregate:" <> diag
  end

  test "the budget sweep's per-note rows read chunk_points per note under RLS", %{user: user} do
    %{sql: sql, params: params} =
      recorded(fn -> ReconcileEmbeddings.budget_sweep(@users) end, ~r/"index_tier"/)

    plans = QueryPlan.rls_plans(user.id, sql, params, analyze: false, bitmapscan: false)

    for {_kind, plan} <- plans, do: assert_per_note!(plan, sql)
  end

  test "the exact point count reads chunk_points per note under RLS", %{user: user} do
    %{sql: sql, params: params} =
      recorded(fn -> Indexing.point_count(user.id, exact: true) end, ~r/count/)

    plans = QueryPlan.rls_plans(user.id, sql, params, analyze: false, bitmapscan: false)

    for {_kind, plan} <- plans, do: assert_per_note!(plan, sql)
  end

  # Spec A3: with `user_id` in the index the RLS policy is checked on the
  # index entry, so the exact count reads index pages only. Prod 2026-12-12:
  # an Index Scan on `chunk_points_note_id_position_index` with
  # `Filter: (user_id = tenant)` fetched all 239,515 heap rows of the biggest
  # tenant, 10-14 s inside an embed pass. Planned as a vacuumed prod table
  # (`vacuumed!/1`): a sandbox heap is never all-visible.
  #
  # Still per note: an all-visible covering index also makes a full
  # index-only scan of every tenant's entries look cheap (`user_id` checked
  # as a Filter on each), which would read all ~1.7M prod entries per count
  # instead of the tenant's own. The index name alone would pass that plan.
  test "the exact point count is index-only on the covering index under RLS", %{user: user} do
    %{sql: sql, params: params} =
      recorded(fn -> Indexing.point_count(user.id, exact: true) end, ~r/count/)

    QueryPlan.vacuumed!(["chunk_points"])
    plans = QueryPlan.rls_plans(user.id, sql, params, analyze: false, bitmapscan: false)

    for {_kind, plan} <- plans do
      assert plan =~ "Index Only Scan using chunk_points_note_position_cover on chunk_points",
             "chunk_points not index-only:\n#{plan}\n\n#{sql}"

      assert_per_note!(plan, sql)
    end
  end

  test "the counts are unchanged: rows per user, rows per note", %{user: user, users: users} do
    assert Indexing.point_count(user.id, exact: true) == @notes * @rows

    totals = Map.new(Repo.all(Indexing.points_by_user(exact: true), skip_tenant_check: true))

    for u <- users, do: assert(totals[u.id] == @notes * @rows)
  end
end
