defmodule Engram.Release.IndexContractTest do
  @moduledoc """
  SQL phase 2 T2a's owner-run boot step (`Engram.Release.IndexContract`):
  the post-state index set, the primary key swaps onto the covering indexes,
  its guards and its kill switch.

  The step runs outside the sandbox (CONCURRENTLY cannot run in a
  transaction), so each test snapshots the affected index definitions first
  and puts them back on exit: the shared test DB ends as the migrations
  leave it.
  """
  use Engram.DataCase, async: false

  import Engram.ServiceFlagsHelpers, only: [use_source: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Release.IndexContract
  alias Engram.Repo

  @dropped ~w(notes_reconcile_due_v2 chunk_points_note_id_position_index attachments_name_key_live)
  @covers ~w(name_terms_key_cover chunk_points_point_id_cover)
  @kept ~w(notes_reconcile_due_v3 chunk_points_note_position_cover attachments_folder_ref_live
           note_links_link_keys_stale_index attachments_link_keys_stale_index
           vault_daily_metrics_user_id_index notes_user_id_vault_id_folder_hmac_index)
  @tables ~w(name_terms chunk_points)

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp indexes(names) do
    unboxed(fn ->
      Repo.query!("SELECT indexname FROM pg_indexes WHERE indexname = ANY($1) ORDER BY 1", [names]).rows
      |> List.flatten()
    end)
  end

  defp key_index(table) do
    unboxed(fn ->
      %{rows: [[name, included]]} =
        Repo.query!(
          """
          SELECT ci.relname, i.indnatts > i.indnkeyatts FROM pg_constraint c
          JOIN pg_index i ON i.indexrelid = c.conindid JOIN pg_class ci ON ci.oid = i.indexrelid
          WHERE c.conrelid = $1::regclass AND c.contype = 'p'
          """,
          [table]
        )

      {name, included}
    end)
  end

  setup do
    Engram.DataMigrations.reset_cache()

    defs =
      unboxed(fn ->
        Repo.query!("DELETE FROM data_migrations WHERE name = $1", [IndexContract.name()])

        Repo.query!(
          "SELECT indexname, indexdef FROM pg_indexes WHERE indexname = ANY($1) AND NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = indexname)",
          [@dropped ++ @covers ++ ["notes_reconcile_due_v3"]]
        ).rows
      end)

    assert length(defs) == 6, "test DB lacks the T1a indexes: #{inspect(defs)}"

    on_exit(fn ->
      unboxed(fn ->
        for t <- @tables do
          Repo.query!("ALTER TABLE #{t} DROP CONSTRAINT IF EXISTS #{t}_key_not_null")
        end

        # Back to the migrations' keys: plain primary keys, covering indexes.
        for {t, key, cols} <- [
              {"name_terms", "name_terms_pkey", "vault_id, dim, ref_kind, ref_id"},
              {"chunk_points", "chunk_points_pkey", "point_id"}
            ] do
          {_, included} = key_index(t)

          if included do
            Repo.query!("ALTER TABLE #{t} DROP CONSTRAINT #{key}")
            Repo.query!("ALTER TABLE #{t} ADD CONSTRAINT #{key} PRIMARY KEY (#{cols})")
          end
        end

        for [name, ddl] <- defs do
          Repo.query!("DROP INDEX IF EXISTS #{name}")
          Repo.query!(ddl)
        end

        Repo.query!("DELETE FROM data_migrations WHERE name = $1", [IndexContract.name()])
      end)

      Engram.DataMigrations.reset_cache()
    end)

    :ok
  end

  defp run, do: unboxed(fn -> IndexContract.run(Repo) end)

  test "before the step: the old indexes and plain keys are present" do
    assert indexes(@dropped) |> Enum.sort() == Enum.sort(@dropped)
    assert {"name_terms_pkey", false} = key_index("name_terms")
    assert {"chunk_points_pkey", false} = key_index("chunk_points")
  end

  test "post-state: old indexes gone, kept ones kept, keys on the covering indexes" do
    assert run() == :done

    assert indexes(@dropped) == []
    assert indexes(@kept) |> Enum.sort() == Enum.sort(@kept)
    # The covering indexes became the keys (same names as before the swap).
    assert indexes(@covers) == []
    assert {"name_terms_pkey", true} = key_index("name_terms")
    assert {"chunk_points_pkey", true} = key_index("chunk_points")

    # No helper check left behind; key columns are NOT NULL.
    left =
      unboxed(fn ->
        Repo.query!("SELECT conname FROM pg_constraint WHERE conname LIKE '%_key_not_null'").rows
      end)

    assert left == []

    assert unboxed(fn ->
             Repo.query!(
               "SELECT attnotnull FROM pg_attribute WHERE attrelid = 'chunk_points'::regclass AND attname = 'point_id'"
             ).rows
           end) == [[true]]
  end

  test "(note_id, position) stays unique after the old index is dropped" do
    assert run() == :done

    assert [[1]] =
             unboxed(fn ->
               Repo.query!("""
               SELECT count(*)::int FROM pg_indexes WHERE tablename = 'chunk_points'
                 AND indexdef LIKE 'CREATE UNIQUE INDEX % (note_id, "position")%'
               """).rows
             end)
  end

  test "a second run is a no-op (ledger done)" do
    assert run() == :done
    assert run() == :skipped
  end

  test "defers, and drops nothing, while a replacement index is missing" do
    unboxed(fn -> Repo.query!("DROP INDEX notes_reconcile_due_v3") end)

    assert run() == :deferred
    assert "notes_reconcile_due_v2" in indexes(@dropped)
    assert {"name_terms_pkey", false} = key_index("name_terms")
  end

  test "the kill switch (flag index_contract=false) stops the step" do
    use_source(%{"index_contract" => false})
    assert run() == :disabled
    assert indexes(@dropped) |> Enum.sort() == Enum.sort(@dropped)
  end

  test "swap_statements names the key, the cover and a NOT NULL proof" do
    [add, validate, alter, drop] = IndexContract.swap_statements(hd(IndexContract.swaps()))

    assert add =~
             "CHECK (vault_id IS NOT NULL AND dim IS NOT NULL AND ref_kind IS NOT NULL AND ref_id IS NOT NULL) NOT VALID"

    assert validate =~ "VALIDATE CONSTRAINT name_terms_key_not_null"

    assert alter =~
             "DROP CONSTRAINT name_terms_pkey, ADD CONSTRAINT name_terms_pkey PRIMARY KEY USING INDEX name_terms_key_cover"

    assert drop =~ "DROP CONSTRAINT IF EXISTS name_terms_key_not_null"
  end
end
