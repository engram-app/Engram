defmodule Engram.Release.IndexContractTest do
  @moduledoc """
  SQL phase 2 T2a (`Engram.Release.IndexContract`): the boot step's drops and
  kill switch, and the primary key swaps onto the covering indexes.

  Both run outside the sandbox (CONCURRENTLY cannot run in a
  transaction), so each test snapshots the affected index definitions first
  and puts them back on exit: the shared test DB ends as the migrations
  leave it.
  """
  use Engram.DataCase, async: false

  import Engram.RealConnections, only: [hold: 1, release: 1]
  import Engram.ServiceFlagsHelpers, only: [start_flags: 1, use_source: 1]

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.DataMigrations
  alias Engram.Release.BootStep
  alias Engram.Release.IndexContract
  alias Engram.Release.IndexWindow
  alias Engram.Repo

  @dropped ~w(notes_reconcile_due_v2 chunk_points_note_id_position_index notes_folder_live)
  @covers ~w(name_terms_key_cover chunk_points_point_id_cover)
  @kept ~w(notes_reconcile_due_v3 chunk_points_note_position_cover attachments_folder_ref_live
           attachments_name_key_live
           note_links_link_keys_stale_index attachments_link_keys_stale_index
           vault_daily_metrics_user_id_index notes_user_id_vault_id_folder_hmac_index
           notes_folder notes_folder_marker notes_folder_ref_live_id)
  @tables ~w(name_terms chunk_points)
  @swap_step "index_key_swap"
  @ledgers ["index_contract", @swap_step]

  # `mix test` builds the DB through `Engram.Release.migrate/0`, which runs
  # the boot step: the test DB starts in the POST state, without these.
  # Each test puts them back (as the migrations' `down` does) and exit
  # returns the DB to the post state, the way ChunksContractTest does.
  @old_indexes [
    {"notes_reconcile_due_v2",
     """
     CREATE INDEX notes_reconcile_due_v2 ON notes (updated_at)
       WHERE kind = 'note' AND deleted_at IS NULL
         AND (embed_hash IS NULL OR embed_hash <> content_hash OR dense_indexed_hash IS NULL)
         AND (embed_budget_parked IS NOT TRUE OR embed_hash IS DISTINCT FROM content_hash)
     """},
    {"chunk_points_note_id_position_index",
     "CREATE UNIQUE INDEX chunk_points_note_id_position_index ON chunk_points (note_id, position)"},
    {"notes_folder_live",
     """
     CREATE INDEX notes_folder_live ON notes (vault_id, folder_id) INCLUDE (id, user_id)
       WHERE deleted_at IS NULL AND kind = 'note'
     """}
  ]

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp indexes(names) do
    unboxed(fn ->
      Repo.query!("SELECT indexname FROM pg_indexes WHERE indexname = ANY($1) ORDER BY 1", [names]).rows
      |> List.flatten()
    end)
  end

  # `unboxed_run` does not nest: the inner run checks the connection in, and
  # the rest of the outer block falls back to the test's sandbox, where its
  # DDL is rolled back and its row locks block the next connection. Inside an
  # `unboxed` block, call `key_index!/1`.
  defp key_index(table), do: unboxed(fn -> key_index!(table) end)

  defp key_index!(table) do
    %{rows: [[name, included]]} =
      Repo.query!(
        """
        SELECT ci.relname, i.indnatts > i.indnkeyatts FROM pg_constraint c
        JOIN pg_index i ON i.indexrelid = c.conindid JOIN pg_class ci ON ci.oid = i.indexrelid
        WHERE c.conrelid = $1::text::regclass AND c.contype = 'p'
        """,
        [table]
      )

    {name, included}
  end

  setup do
    Engram.DataMigrations.reset_cache()

    defs =
      unboxed(fn ->
        Repo.query!("DELETE FROM data_migrations WHERE name = ANY($1)", [@ledgers])

        Repo.query!(
          "SELECT indexname, indexdef FROM pg_indexes WHERE indexname = ANY($1) AND NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = indexname)",
          [@covers ++ ["notes_reconcile_due_v3", "notes_folder_ref_live_id"]]
        ).rows
      end)

    unboxed(fn ->
      for {name, ddl} <- @old_indexes do
        Repo.query!("DROP INDEX IF EXISTS #{name}")
        Repo.query!(ddl)
      end
    end)

    assert length(defs) == 4, "test DB lacks the replacement indexes: #{inspect(defs)}"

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
          {_, included} = key_index!(t)

          if included do
            Repo.query!("ALTER TABLE #{t} DROP CONSTRAINT #{key}")
            Repo.query!("ALTER TABLE #{t} ADD CONSTRAINT #{key} PRIMARY KEY (#{cols})")
          end
        end

        for [name, ddl] <- defs do
          Repo.query!("DROP INDEX IF EXISTS #{name}")
          Repo.query!(ddl)
        end

        for {name, _} <- @old_indexes, do: Repo.query!("DROP INDEX IF EXISTS #{name}")

        Repo.query!("DELETE FROM data_migrations WHERE name = ANY($1)", [@ledgers])
      end)

      Engram.DataMigrations.reset_cache()

      :ok =
        unboxed(fn ->
          Engram.DataMigrations.mark_done(IndexContract.name(), IndexContract.step().version)
        end)
    end)

    :ok
  end

  defp run do
    [{_, result}] = unboxed(fn -> BootStep.run_all(Repo, [IndexContract.step()]) end)
    result
  end

  defp swap, do: unboxed(fn -> IndexContract.swap_keys(Repo) end)

  # The swap's helper checks still present (other tables have their own).
  defp left_checks do
    names = Enum.map(@tables, &"#{&1}_key_not_null")

    unboxed(fn ->
      Repo.query!("SELECT conname FROM pg_constraint WHERE conname = ANY($1)", [names]).rows
    end)
  end

  test "before the step: the old indexes and plain keys are present" do
    assert indexes(@dropped) |> Enum.sort() == Enum.sort(@dropped)
    assert {"name_terms_pkey", false} = key_index("name_terms")
    assert {"chunk_points_pkey", false} = key_index("chunk_points")
  end

  test "the boot step drops but no longer swaps the keys" do
    assert run() == :done
    assert indexes(@dropped) == []
    assert indexes(@covers) |> Enum.sort() == Enum.sort(@covers)
    assert {"name_terms_pkey", false} = key_index("name_terms")
    assert {"chunk_points_pkey", false} = key_index("chunk_points")
  end

  test "post-state: old indexes gone, kept ones kept, keys on the covering indexes" do
    assert run() == :done
    assert swap() == :ok

    assert indexes(@dropped) == []
    assert indexes(@kept) |> Enum.sort() == Enum.sort(@kept)
    # The covering indexes became the keys (same names as before the swap).
    assert indexes(@covers) == []
    assert {"name_terms_pkey", true} = key_index("name_terms")
    assert {"chunk_points_pkey", true} = key_index("chunk_points")

    # No helper check left behind; key columns are NOT NULL.
    assert left_checks() == []

    assert unboxed(fn ->
             Repo.query!(
               "SELECT attnotnull FROM pg_attribute WHERE attrelid = 'chunk_points'::regclass AND attname = 'point_id'"
             ).rows
           end) == [[true]]
  end

  # `Engram.Folders.WalkSql.attachment_name_match/0` (the by-path lookup in
  # a vault with a folder moved without a cascade) probes it by
  # `(vault_id, name_key)`; `Engram.Attachments.LocationRlsPlanTest` pins
  # the plan. Dropping it makes that lookup read the vault's attachments.
  test "attachments_name_key_live survives: the moved-folder by-name lookup reads it" do
    assert run() == :done
    assert indexes(["attachments_name_key_live"]) == ["attachments_name_key_live"]
  end

  test "a check left by a deferred run is dropped on the rerun after the swap" do
    assert swap() == :ok

    unboxed(fn ->
      Repo.query!(
        "ALTER TABLE name_terms ADD CONSTRAINT name_terms_key_not_null CHECK (vault_id IS NOT NULL) NOT VALID"
      )
    end)

    assert swap() == :ok

    assert left_checks() == []
  end

  # ADD/DROP CONSTRAINT CHECK take ACCESS EXCLUSIVE: while one waits, every
  # read of the table queues behind it, so the wait is the 1 s hot-table
  # bound (3 attempts, about 4 s), not the 5 s default (about 16 s, the
  # whole boot budget).
  test "a busy name_terms defers the swap within the short lock wait" do
    blocker = hold(fn -> Repo.query!("LOCK TABLE name_terms IN ACCESS SHARE MODE") end)

    {us, result} = :timer.tc(fn -> swap() end)
    release(blocker)

    assert {:defer, _} = result
    assert {"name_terms_pkey", false} = key_index("name_terms")
    assert div(us, 1000) < 8_000, "waited #{div(us, 1000)} ms for the name_terms lock"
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

  test "swap_keys is idempotent and resumes after a deferred check drop" do
    assert swap() == :ok
    assert swap() == :ok

    # A run that swapped but timed out dropping the check: the keys are
    # swapped, the check remains. The rerun finishes the drop.
    unboxed(fn ->
      Repo.query!(
        "ALTER TABLE chunk_points ADD CONSTRAINT chunk_points_key_not_null CHECK (point_id IS NOT NULL) NOT VALID"
      )
    end)

    assert swap() == :ok
    assert {"chunk_points_pkey", true} = key_index("chunk_points")

    assert left_checks() == []
  end

  test "a session may raise the statement cap above the boot's 15 s" do
    session = %{repo: Repo, deadline: System.monotonic_time(:millisecond) + 300_000}

    assert BootStep.statement_ms(session) == 15_000
    assert BootStep.statement_ms(Map.put(session, :max_statement_ms, 120_000)) == 120_000
  end

  test "defers, and drops nothing, while a replacement index is missing" do
    unboxed(fn -> Repo.query!("DROP INDEX notes_reconcile_due_v3") end)

    assert run() == :deferred
    assert "notes_reconcile_due_v2" in indexes(@dropped)
    assert {"name_terms_pkey", false} = key_index("name_terms")
  end

  # T4b (Engram#3054): prod closed version 1, so the third drop needs version 2.
  test "an install that closed version 1 runs the step again" do
    :ok = unboxed(fn -> DataMigrations.mark_done(IndexContract.name(), 1) end)

    assert run() == :done
    assert indexes(["notes_folder_live"]) == []
  end

  test "defers, and keeps notes_folder_live, while notes_folder_ref_live_id is missing" do
    unboxed(fn -> Repo.query!("DROP INDEX notes_folder_ref_live_id") end)

    assert run() == :deferred
    assert indexes(["notes_folder_live"]) == ["notes_folder_live"]
  end

  test "the kill switch (flag index_contract=false) stops the step" do
    _ = start_flags(%{"index_contract" => false})
    assert run() == :disabled
    assert indexes(@dropped) |> Enum.sort() == Enum.sort(@dropped)
  end

  # A drop cannot be undone by the next boot: a switch nobody can read is
  # not treated as on.
  test "an unreadable flags source stops the drops" do
    path = Path.join(System.tmp_dir!(), "idx_flags_#{System.unique_integer([:positive])}.json")
    File.write!(path, "not json")
    on_exit(fn -> File.rm(path) end)
    use_source({:file, path})

    assert run() == :disabled
    assert indexes(@dropped) |> Enum.sort() == Enum.sort(@dropped)
  end

  # The window's step (`entrypoint.sh index-window`, Engram#3147).
  defp window(flag, abort \\ :absent) do
    flags = fn
      :index_window_abort -> abort
      :index_key_swap -> flag
    end

    unboxed(fn -> IndexWindow.run(Repo, steps: [@swap_step], flag: flags) end)
  end

  defp swap_done? do
    DataMigrations.reset_cache()
    unboxed(fn -> DataMigrations.done?(@swap_step, 1) end)
  end

  test "the index window swaps the keys and closes its ledger" do
    assert window(true) == [{@swap_step, :done}]
    assert {"name_terms_pkey", true} = key_index("name_terms")
    assert {"chunk_points_pkey", true} = key_index("chunk_points")
    assert swap_done?()
    assert window(true) == [{@swap_step, :skipped}]
  end

  test "the window's swap stays off unless its flag is true, and obeys the abort flag" do
    assert window(:absent) == [{@swap_step, :disabled}]
    assert window(false) == [{@swap_step, :disabled}]
    assert window(true, true) == [{@swap_step, {:error, :abort_flag}}]
    assert {"name_terms_pkey", false} = key_index("name_terms")
    refute swap_done?()
  end

  test "a deferred swap logs aborted, exits 1 and leaves the ledger open" do
    unboxed(fn -> Repo.query!("DROP INDEX name_terms_key_cover") end)

    {result, log} = with_log(fn -> window(true) end)

    assert [{@swap_step, {:error, {:deferred, _}}}] = result
    assert IndexWindow.exit_code(result) == 1
    assert log =~ "index_window aborted reason=deferred cover_missing name_terms_key_cover"
    refute swap_done?()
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
