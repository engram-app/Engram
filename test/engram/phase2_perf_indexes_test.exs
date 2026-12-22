defmodule Engram.Phase2PerfIndexesTest do
  # SQL phase 2, T1a (spec A1, A3, A4, A5, A8): the indexes and the `notes`
  # fillfactor the T1a migrations add, read from the catalog. Each plan test
  # beside its statement proves the planner reads them:
  # ReconcileEmbeddingsIndexPlanTest (A1), BudgetSweepPlanTest (A3),
  # NameTermsTest "query plans" (A4), OrphanSweepPlanTest (A5).
  #
  # The three covering indexes are UNIQUE: T2 drops the old unique index
  # (A3) and swaps the two primary keys onto them (A4, A5), so each must
  # already enforce the key it takes over.
  use Engram.DataCase, async: true

  @covering [
    {"chunk_points_note_position_cover", ~w(note_id position), ~w(user_id token_count char_end)},
    {"name_terms_key_cover", ~w(vault_id dim ref_kind ref_id), ~w(user_id)},
    {"chunk_points_point_id_cover", ~w(point_id), ~w(note_id user_id)}
  ]

  # Key and INCLUDE columns in index order, unique, valid, predicate.
  defp index(name) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT i.indisunique, i.indisvalid, i.indnkeyatts,
               array(SELECT a.attname::text
                     FROM unnest(i.indkey::int2[]) WITH ORDINALITY k(attnum, ord)
                     JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
                     ORDER BY k.ord),
               pg_get_expr(i.indpred, i.indrelid)
        FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relname = $1 AND c.relnamespace = 'public'::regnamespace
        """,
        [name]
      )

    case rows do
      [[unique, valid, nkey, cols, pred]] ->
        {keys, include} = Enum.split(cols, nkey)
        %{unique: unique, valid: valid, keys: keys, include: include, pred: pred}

      [] ->
        flunk("index #{name} does not exist")
    end
  end

  for {name, keys, include} <- @covering do
    test "#{name} is valid, UNIQUE on its key, and covers #{Enum.join(include, ", ")}" do
      assert %{
               unique: true,
               valid: true,
               keys: unquote(keys),
               include: unquote(include),
               pred: nil
             } = index(unquote(name))
    end
  end

  test "notes_reconcile_due_v3 is a partial (updated_at) index" do
    assert %{unique: false, valid: true, keys: ["updated_at"], include: [], pred: pred} =
             index("notes_reconcile_due_v3")

    assert is_binary(pred)
  end

  # The predicate, evaluated on real rows: a due note is in it, a floor-tier
  # (keyword-only) note with unchanged content is not, and neither is an
  # unchanged budget park. (`notes_reconcile_due_v2`, which held the floor
  # note, is dropped by `Engram.Release.IndexContract`, which the test DB's
  # setup runs; its test creates the old index back.)
  test "notes_reconcile_due_v3 holds due notes, not floor notes or unchanged parks" do
    user = insert(:user)
    vault = insert(:vault, user: user)
    done = :crypto.hash(:sha256, "# Test note content") |> Base.encode16(case: :lower)

    due = insert(:note, user: user, vault: vault, embed_hash: nil)
    dense_missing = insert(:note, user: user, vault: vault, embed_hash: done)

    floor =
      insert(:note, user: user, vault: vault, embed_hash: done, index_tier: "floor")

    parked =
      insert(:note,
        user: user,
        vault: vault,
        embed_hash: done,
        embed_budget_parked: true
      )

    in_index = fn name ->
      pred = index(name).pred

      %{rows: rows} =
        Repo.query!(
          "SELECT id FROM notes WHERE vault_id = $1 AND (#{pred})",
          [Ecto.UUID.dump!(vault.id)]
        )

      MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)
    end

    v3 = in_index.("notes_reconcile_due_v3")
    assert MapSet.equal?(v3, MapSet.new([due.id, dense_missing.id]))
    refute MapSet.member?(v3, floor.id)
    refute MapSet.member?(v3, parked.id)
  end

  test "notes keeps 30% of each page free for HOT updates" do
    %{rows: [[opts]]} =
      Repo.query!(
        "SELECT reloptions FROM pg_class " <>
          "WHERE relname = 'notes' AND relnamespace = 'public'::regnamespace"
      )

    assert "fillfactor=70" in (opts || [])
  end
end
