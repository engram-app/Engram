defmodule Engram.Workers.OrphanSweepPlanTest do
  # Spec A5 (SQL phase 2 T1a): `OrphanSweep`'s chunk walk
  # (`PointIds.chunk_page/3`) reads every `chunk_points` row in `point_id`
  # order with its `note_id` and `user_id`. On `chunk_points_pkey` each
  # entry was a random heap read (heap order is unrelated to `point_id`):
  # ~60 s a day, the top prod statement by total time (418 s a week,
  # 2026-12-12). `chunk_points_point_id_cover` includes both columns, so the
  # walk reads index pages only.
  #
  # Planned as the sweep runs: generic plan, as `engram_maintenance` (the
  # cross-tenant login), on a rewritten table whose visibility map counts as
  # set (a vacuumed prod table; a sandbox heap is never all-visible).
  #
  # `notes` and `vaults` are rewritten and ANALYZEd too: the walk joins them,
  # and their statistics decide which side drives the join. Left to whatever
  # earlier tests or autovacuum stored, the planner once guessed 1 live note
  # and drove the walk from `notes`, probing `chunk_points` per note and
  # sorting (merge-group run 49083843128). As
  # ReconcileEmbeddingsIndexPlanTest does, the plan then depends only on this
  # test's rows.
  #
  # `chunk_points` is rewritten in note order, as prod writes it: `point_id` is
  # random there. In `point_id` order (`fresh`'s default) the primary key read
  # the heap in sequence and cost 17.77 against the cover's 15.78, and lost that
  # lead when CLUSTER kept rows another test had committed and deleted (it must
  # while an older transaction is open): 27.77 for the cover, 25.77 for the
  # primary key (#3259). In note order the same two are 27.77 and 99.77.
  #
  # `async: false`: `fresh` rewrites the tables under ACCESS EXCLUSIVE.
  use Engram.DataCase, async: false

  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Vector.PointIds

  @notes 20
  @rows 10

  setup do
    for _ <- 1..3 do
      user = insert(:user)
      vault = insert(:vault, user: user)
      ids = for n <- insert_list(@notes, :note, user: user, vault: vault), do: n.id

      Repo.query!(
        """
        INSERT INTO chunk_points (point_id, note_id, user_id, position)
        SELECT gen_random_uuid(), n, $2, g
        FROM unnest($1::uuid[]) n, generate_series(0, $3 - 1) g
        """,
        [Enum.map(ids, &Ecto.UUID.dump!/1), Ecto.UUID.dump!(user.id), @rows]
      )
    end

    :ok
  end

  test "the chunk walk is an index-only scan of chunk_points_point_id_cover" do
    {page, queries} =
      QueryRecorder.record(fn -> PointIds.chunk_page(Ecto.UUID.generate(), 100) end)

    assert is_list(page)
    assert [sql | _] = QueryPlan.reading(queries, "chunk_points")

    opts = [
      role: "engram_maintenance",
      analyze: ["chunk_points", "notes", "vaults"],
      fresh: true,
      heap_order: %{"chunk_points" => "chunk_points_note_position_cover"},
      all_visible: true,
      bitmapscan: false
    ]

    plan = QueryPlan.generic_plan(sql, opts)

    # The plan without the primary key, with table and index sizes: what the
    # cover would have cost, should this ever fail again.
    rival =
      QueryPlan.generic_plan(sql, [without: ["chunk_points_pkey"], sizes: true] ++ opts)

    assert plan =~ "Index Only Scan using chunk_points_point_id_cover on chunk_points",
           "plan:\n#{plan}\n\nwithout the primary key:\n#{rival}\n\nsql:\n#{sql}"
  end
end
