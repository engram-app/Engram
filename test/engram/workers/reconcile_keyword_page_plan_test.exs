defmodule Engram.Workers.ReconcileKeywordPagePlanTest do
  # The reconcile walk's page read (review L4), planned as prod runs it: as
  # `engram_app` under FORCE RLS, custom and generic (`QueryPlan.rls_plans/3`).
  # One page of a user's notes must stop at its LIMIT; it never aggregates
  # every note and chunk of the user first (a GROUP BY under the LIMIT made a
  # large user's walk O(notes^2 / page)).
  #
  # And a page starts at its cursor inside the user (Engram#2873): the read
  # that drives it is bound by the user AND the note id it resumes after,
  # so a page costs its own rows, not the user's earlier notes nor other
  # tenants' notes interleaved in id order.
  use Engram.DataCase, async: false

  alias Engram.QueryPlan
  alias Engram.Repo
  alias Engram.Workers.ReconcileKeywordIndex

  # Prod's shape: many tenants of similar size, so one user is a small
  # fraction of `notes` and `note_bodies`, and ids interleave tenants
  # (UUIDv7 creation order). On a two-tenant table every index ties and the
  # pick flaps (docs/context/notes-generic-plan-mis-pick.md).
  @tenants 30
  @per_tenant 40

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)

    others =
      for _ <- 1..@tenants do
        {:ok, other} = Engram.Fixtures.user_with_dek_fixture()
        {other, insert(:vault, user: other)}
      end

    # Round-robin over the tenants, this user last in each round.
    tenants = others ++ [{user, vault}]

    ids =
      Engram.Fixtures.insert_built!(
        for _ <- 1..@per_tenant, {u, v} <- tenants, do: build(:note, user: u, vault: v)
      )

    notes = Enum.take_every(Enum.drop(ids, @tenants), @tenants + 1)

    for t <- ~w(notes note_bodies),
        do: Repo.query!("ALTER TABLE #{t} ALTER COLUMN user_id SET (n_distinct = 40)")

    QueryPlan.fresh!("notes")
    QueryPlan.fresh!("note_bodies")
    %{user: user, notes: notes}
  end

  defp plans(user, after_note, size) do
    {sql, params} = Repo.to_sql(:all, ReconcileKeywordIndex.page_query(user.id, after_note, size))
    # Sorts off, as `ReconcileKeywordIndex` runs it (`Repo.index_order_only/2`).
    QueryPlan.rls_plans(user.id, sql, params, sort: false)
  end

  test "a page reads its notes in id order and stops at the limit", %{user: user} do
    %{custom: custom, generic: generic} = plans(user, Ecto.UUID.generate(), 20)

    for plan <- [custom, generic] do
      assert plan =~ ~r/\ALimit/, "the page is not a streaming LIMIT\n" <> plan

      refute plan =~ ~r/HashAggregate|GroupAggregate|Sort/,
             "the page aggregates or sorts\n" <> plan
    end
  end

  test "a page is driven by (user, id after the cursor), not a walk from the start",
       %{user: user, notes: notes} do
    cursor = notes |> Enum.sort() |> Enum.at(9)
    %{custom: custom, generic: generic} = plans(user, cursor, 20)

    for plan <- [custom, generic] do
      # The page's driving read (alias n0) and its node's lines.
      [driver, node] =
        Regex.run(
          ~r/((?:Index|Bitmap Heap|Seq) Scan[^\n]* on (?:note_bodies|notes) n0\b)[^\n]*\n((?:\s+[A-Z][^\n]*\n)*)/,
          plan,
          capture: :all_but_first
        ) || flunk("no driving read of the page\n" <> plan)

      # Bound by the user and the cursor (`note_id > $after`), in index order.
      assert driver =~ "Index Scan using note_bodies_user_note_head" and
               node =~ ~r/Index Cond: \(\(user_id = [^\n]*note_id > /,
             "page not bound by user and cursor: #{driver}\n" <> plan

      # Its 20 rows only: no other tenant's rows read and dropped (the old
      # read took every note of the user after the cursor, then sorted).
      refute node =~ "Rows Removed by Filter", "the page reads rows it throws away\n" <> plan
    end
  end

  test "pages walk every live note of the user exactly once, in id order",
       %{user: user, notes: notes} do
    trashed = Enum.at(notes, 10)

    Repo.query!("UPDATE notes SET deleted_at = now() WHERE id = $1", [Ecto.UUID.dump!(trashed)])

    live = notes |> List.delete(trashed) |> Enum.sort()

    walked =
      Stream.unfold(nil, fn
        :end ->
          nil

        cursor ->
          {:ok, rows} =
            Repo.with_tenant(user.id, fn ->
              Repo.all(ReconcileKeywordIndex.page_query(user.id, cursor, 16))
            end)

          ids = Enum.map(rows, &elem(&1, 0))
          {ids, if(length(ids) == 16, do: List.last(ids), else: :end)}
      end)
      |> Enum.flat_map(& &1)

    assert walked == live
  end
end
