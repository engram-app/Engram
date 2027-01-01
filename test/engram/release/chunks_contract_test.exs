defmodule Engram.Release.ChunksContractTest do
  @moduledoc """
  Release R5's owner-run boot step (`Engram.Release.ChunksContract`): drops
  the legacy `chunks` table and its counter trigger function, waits for the
  rollback floor, and on an install whose `chunk_points_backfill` copy is
  still open copies the missing twins first. Red without the step: the
  table, its function and its dependents are all still in the migrated
  schema.

  The step runs outside the sandbox (its DDL commits), so each test commits
  its rows, first puts the table back with the drops migration's own `down`
  statements (empty), and on exit drops it again, so the shared test DB ends on
  prod's shape (`Engram.ProdShape`).
  """
  use Engram.DataCase, async: false

  import Engram.RealConnections, only: [hold: 1, release: 1]
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.DataMigrations
  alias Engram.Release.{BootStep, ChunksContract}
  alias Engram.Repo

  @copy_ledger "chunk_points_backfill"
  @ledgers ["chunks_contract", @copy_ledger]

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  # `mix test` migrates in its own VM, so the migration module is not loaded
  # here: load it for its `restore_statements/0`.
  setup_all do
    mod = Engram.MigrationFile.load!("20261210130000_drop_chunks_table_drops.exs")
    %{restore: mod.restore_statements()}
  end

  setup %{restore: restore} do
    # A previous run (or another suite) may have left the table dropped.
    unboxed(fn -> Enum.each(restore, &Repo.query!/1) end)
    found = done_ledgers()
    clear_ledgers!()
    floors = Application.fetch_env!(:engram, :contract_floors)
    Application.put_env(:engram, :contract_floors, :assume)
    {:ok, agent} = Agent.start(fn -> [] end)
    Process.put(:owners_agent, agent)

    on_exit(fn ->
      Application.put_env(:engram, :contract_floors, floors)
      owners = Agent.get(agent, & &1)
      Agent.stop(agent)
      delete_owners!(Enum.map(owners, &Ecto.UUID.dump!/1))
      # `delete_owners!` is done, so the table goes back to dropped (prod).
      unboxed(fn -> Engram.ProdShape.recontract!(Repo, ChunksContract) end)
      clear_ledgers!()
      for [n, v] <- found, do: unboxed(fn -> :ok = DataMigrations.mark_done(n, v) end)
    end)

    :ok
  end

  defp done_ledgers do
    unboxed(fn ->
      Repo.query!(
        "SELECT name, version FROM data_migrations " <>
          "WHERE name = ANY($1) AND completed_at IS NOT NULL",
        [@ledgers]
      ).rows
    end)
  end

  defp clear_ledgers! do
    unboxed(fn -> Repo.query!("DELETE FROM data_migrations WHERE name = ANY($1)", [@ledgers]) end)
    DataMigrations.reset_cache()
  end

  # SaaS: the copy closed 2026-12-05.
  defp copy_done!, do: unboxed(fn -> :ok = DataMigrations.mark_done(@copy_ledger, 1) end)

  defp run(opts \\ []),
    do: unboxed(fn -> BootStep.run_all(Repo, [ChunksContract.step()], opts) end)

  defp one(sql, params \\ []), do: unboxed(fn -> Repo.query!(sql, params).rows end)

  defp table?, do: one("SELECT to_regclass('public.chunks') IS NOT NULL") == [[true]]

  defp ledger_done?,
    do:
      one("SELECT completed_at IS NOT NULL FROM data_migrations WHERE name = 'chunks_contract'") ==
        [[true]]

  defp committed_note!(path) do
    {:ok, user} = unboxed(fn -> Engram.Crypto.ensure_user_dek(insert(:user)) end)
    vault = unboxed(fn -> insert(:vault, user: user) end)
    Agent.update(Process.get(:owners_agent), &[user.id | &1])

    {:ok, note} =
      unboxed(fn ->
        Engram.Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")
      end)

    note
  end

  # A legacy `chunks` row of `note` at `position`, as R3 and older wrote it.
  defp legacy_chunk!(note, position) do
    point = Ecto.UUID.generate()

    unboxed(fn ->
      Repo.query!(
        "INSERT INTO chunks (note_id, user_id, vault_id, position, char_start, char_end, " <>
          "token_count, qdrant_point_id, context_hmac, member_hmacs) " <>
          "VALUES ($1, $2, $3, $4, 0, 5, 7, $5, 'stale', ARRAY['00112233445566ff'])",
        [
          Ecto.UUID.dump!(note.id),
          Ecto.UUID.dump!(note.user_id),
          Ecto.UUID.dump!(note.vault_id),
          position,
          Ecto.UUID.dump!(point)
        ]
      )
    end)

    point
  end

  # `table?/0` runs before, not inside, the unboxed block: a nested
  # `unboxed_run` checks the outer connection in on its way out, so the
  # deletes after it ran on the shared sandbox transaction, which held their
  # row locks on notes, vaults and users until the test's owner stopped
  # (after this on_exit). The restore's `REFERENCES notes` then waited on
  # them until the 15 s checkout timeout, and the rolled-back deletes left
  # committed rows behind for later suites.
  defp delete_owners!(ids) do
    table = table?()

    unboxed(fn ->
      if table, do: Repo.query!("DELETE FROM chunks WHERE user_id = ANY($1)", [ids])

      for t <- ~w(notes folders vaults),
          do: Repo.query!("DELETE FROM #{t} WHERE user_id = ANY($1)", [ids])

      Repo.query!("DELETE FROM users WHERE id = ANY($1)", [ids])

      Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = ANY($1)", [
        Enum.map(ids, &Ecto.UUID.load!/1)
      ])
    end)
  end

  test "drops chunks, its function and every dependent object; the next boot skips" do
    copy_done!()
    assert table?()

    assert [{"chunks_contract", :done}] = run()

    refute table?()
    assert one("SELECT to_regproc('public.chunks_sync_note_counts')") == [[nil]]

    for sql <- [
          "SELECT count(*) FROM pg_policy WHERE polname = 'tenant_isolation_chunks'",
          "SELECT count(*) FROM pg_statistic_ext WHERE stxname = 'chunks_user_vault_stats'",
          "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'chunks_sync_note_counts_%'",
          "SELECT count(*) FROM pg_class WHERE relname IN ('chunks_pkey', " <>
            "'chunks_note_id_position_index', 'chunks_vault_id_index', 'idx_chunks_user', " <>
            "'chunks_qdrant_point_id_index')"
        ],
        do: assert(one(sql) == [[0]], sql)

    assert ledger_done?()

    # Done: the next boot reads the ledger and runs nothing.
    assert [{"chunks_contract", :skipped}] = run()
  end

  test "with the copy done it writes no chunk_points row (SaaS: no coverage scan)" do
    copy_done!()
    note = committed_note!("a.md")
    _ = legacy_chunk!(note, 0)

    assert [{"chunks_contract", :done}] = run()
    assert points(note) == [[0]]
  end

  defp points(note),
    do: one("SELECT count(*) FROM chunk_points WHERE note_id = $1", [Ecto.UUID.dump!(note.id)])

  # The copy open and a login row security filters: it would copy nothing and
  # find nothing left.
  test "a login that cannot see every row copies and drops nothing" do
    Engram.RlsMigratorRepo.own_notes!()
    _ = legacy_chunk!(committed_note!("a.md"), 0)

    log =
      capture_log(fn ->
        assert [{"chunks_contract", :deferred}] =
                 unboxed(fn ->
                   BootStep.run_all(Engram.RlsMigratorRepo, [ChunksContract.step()])
                 end)
      end)

    assert log =~ "chunks_contract copy_blind"
    assert table?()
    refute ledger_done?()
  end

  test "below the floor it defers, drops nothing and keeps its ledger open" do
    copy_done!()
    Application.put_env(:engram, :contract_floors, :hold)

    log = capture_log(fn -> assert [{"chunks_contract", :deferred}] = run() end)

    assert log =~ "chunks_contract floor_held; the drop waits for it"
    assert table?()
    refute ledger_done?()
  end

  # A self-host that never ran R4's copy (or set the 0.107.0 latch without
  # copying): the live note's row is copied with no fingerprint and counted;
  # the trashed note's and an already-twinned position are not copied.
  test "an open copy: copies a live note's missing twins, recounts, then drops" do
    live = committed_note!("live.md")
    trashed = committed_note!("trashed.md")
    p0 = legacy_chunk!(live, 0)
    p1 = legacy_chunk!(live, 1)
    _ = legacy_chunk!(trashed, 0)

    [live_id, user_id] = Enum.map([live.id, live.user_id], &Ecto.UUID.dump!/1)

    unboxed(fn ->
      Engram.Fixtures.trash_notes!(trashed.id)

      # Position 1 already has a twin (re-indexed under R4): kept as is.
      Repo.query!(
        "INSERT INTO chunk_points (point_id, note_id, user_id, position, char_start, " <>
          "char_end) VALUES ($1, $2, $3, 1, 0, 9)",
        [Ecto.UUID.dump!(Ecto.UUID.generate()), live_id, user_id]
      )
    end)

    assert [{"chunks_contract", :done}] = run()

    assert one(
             "SELECT position, char_end, token_count, context_hmac, member_fps " <>
               "FROM chunk_points WHERE point_id = $1",
             [Ecto.UUID.dump!(p0)]
           ) == [[0, 5, 7, nil, Base.decode16!("00112233445566FF")]]

    p1_rows = one("SELECT count(*) FROM chunk_points WHERE point_id = $1", [Ecto.UUID.dump!(p1)])
    assert p1_rows == [[0]]
    assert points(live) == [[2]]
    assert points(trashed) == [[0]]
    assert one("SELECT points FROM note_index_state WHERE note_id = $1", [live_id]) == [[2]]
    refute table?()
    assert copy_ledger_done?()
  end

  # More rows than one batch (5,000): the walk resumes past the first
  # batch's last id, copies the rest and counts them all.
  test "an open copy larger than a batch walks on past the cursor" do
    note = committed_note!("big.md")

    [note_id, user_id, vault_id] =
      Enum.map([note.id, note.user_id, note.vault_id], &Ecto.UUID.dump!/1)

    unboxed(fn ->
      Repo.query!(
        "INSERT INTO chunks (note_id, user_id, vault_id, position, char_start, char_end, " <>
          "token_count, qdrant_point_id) " <>
          "SELECT $1, $2, $3, g, 0, 5, 7, gen_random_uuid() FROM generate_series(0, 5001) g",
        [note_id, user_id, vault_id]
      )
    end)

    assert [{"chunks_contract", :done}] = run()
    assert points(note) == [[5002]]
    assert one("SELECT points FROM note_index_state WHERE note_id = $1", [note_id]) == [[5002]]
    refute table?()
  end

  # R4 (the rollback floor) reads the copy ledger (`ChunkRows.copied?/0`):
  # open, a rollback to R4 deletes from the dropped table on every re-index
  # and hard delete, and its hourly copy walks it. So the step closes it.
  test "a table dropped with the copy ledger open closes the ledger for R4" do
    unboxed(fn -> Repo.query!("DROP TABLE chunks") end)

    assert [{"chunks_contract", :done}] = run()
    assert copy_ledger_done?()
  end

  defp copy_ledger_done?,
    do:
      one(
        "SELECT completed_at IS NOT NULL FROM data_migrations WHERE name = $1 AND version = 1",
        [@copy_ledger]
      ) == [[true]]

  # Dropping chunks_note_id_fkey takes ACCESS EXCLUSIVE on `notes`: while it
  # waits, every notes read queues behind it. With a reader holding `notes`,
  # the step gives up after about 1 s an attempt (3 attempts), not 5 s.
  test "a key drop waits at most 1 s an attempt on its hot parent" do
    copy_done!()
    holder = hold(fn -> Repo.query!("LOCK TABLE notes IN ACCESS SHARE MODE") end)

    {us, log} =
      :timer.tc(fn ->
        capture_log(fn -> assert [{"chunks_contract", :deferred}] = run() end)
      end)

    release(holder)

    assert log =~ "chunks_contract drop lock timeout attempt=1"
    assert table?()
    assert div(us, 1_000) < 8_000
  end

  test "rerun from a half-applied state finishes (every statement is idempotent)" do
    copy_done!()
    unboxed(fn -> Repo.query!("ALTER TABLE chunks DROP CONSTRAINT chunks_note_id_fkey") end)

    assert [{"chunks_contract", :done}] = run()
    refute table?()
  end

  test "the DDL is the migration's: three key drops, the table, the function" do
    {copy, left, drops} = ChunksContract.split(ChunksContract.statements())
    assert copy =~ ~r/INSERT INTO chunk_points/
    # A keyset walk: a batch starts past the last one, so a boot reads the
    # table once instead of rescanning every copied row per batch.
    assert copy =~ ~r/WHERE c\.id > \$1\b/
    assert left =~ ~r/\A\s*SELECT EXISTS/
    assert length(drops) == 5
    assert Enum.at(drops, 3) == "DROP TABLE IF EXISTS chunks"
  end
end
