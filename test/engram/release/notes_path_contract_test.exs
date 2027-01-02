defmodule Engram.Release.NotesPathContractTest do
  @moduledoc """
  Release P's owner-run boot step (`Engram.Release.NotesPathContract`):
  drops the seven live-path indexes, `notes_basename` and the four link-key
  columns, keeps the tombstone path columns and indexes, and waits (defers,
  never fails boot) for the name guard and for every live note to carry a
  `name_key`. Red without the step: every drop assertion below fails on the
  migrated schema.

  The step runs outside the sandbox (CONCURRENTLY cannot run in a
  transaction), so each test commits its rows and, on exit, puts the schema
  back with the drops migration's own `down` statements, so the shared test
  DB ends as release N leaves it.
  """
  use Engram.DataCase, async: false

  import Engram.ServiceFlagsHelpers, only: [use_source: 1]
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.DataMigrations
  alias Engram.DataMigrations.NoteNameKey
  alias Engram.Notes.Location
  alias Engram.Release.{BootStep, NotesPathContract, NotesPathExpand}
  alias Engram.{Repo, ServiceConfig}

  @dropped_indexes ~w(notes_path_live notes_user_vault_path_v2 notes_manifest
                      notes_manifest_long_path notes_path_ci
                      notes_user_id_vault_id_path_ci_hmac_index
                      notes_user_id_vault_id_basename_hmac_path_length_index notes_basename)
  @dropped_columns ~w(path_ci_hmac path_ci_id path_length path_len)
  @tombstone_indexes ~w(notes_path_tomb notes_vault_path_tombstone_index)
  @tombstone_columns ~w(path_ciphertext path_nonce path_hmac path_id)

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  # `mix test` migrates in its own VM, so the migration module is not loaded
  # here (nor known to the compiler): load it for its `restore_statements/0`.
  # The name is read at runtime, as note_folder_hash_prep_timeout_test does.
  setup_all do
    mod = Engram.MigrationFile.load!("20261129100000_drop_notes_path_keys_drops.exs")
    %{restore: mod.restore_statements()}
  end

  setup %{restore: restore} do
    # This suite starts from release O's shape, with the columns back.
    unboxed(fn -> Enum.each(restore, &Repo.query!/1) end)

    unboxed(fn -> Engram.ProdShape.recontract!(Repo, NotesPathExpand) end)

    # The ledgers as found, put back on exit: `mix test` runs the boot steps
    # (`engram.migrate`) before the suite, so a ledger this test leaves open
    # makes the next run's migrate apply the drop to the shared test DB.
    found = done_ledgers()
    clear_ledger!()
    # Prod's state: the name ledgers done. The precondition tests reopen them.
    names_done!()
    # The drop itself, here: config/test.exs holds it (`:hold`).
    floors = Application.fetch_env!(:engram, :contract_floors)
    Application.put_env(:engram, :contract_floors, :assume)
    {:ok, agent} = Agent.start(fn -> [] end)
    Process.put(:owners_agent, agent)

    on_exit(fn ->
      Application.put_env(:engram, :contract_floors, floors)
      owners = Agent.get(agent, & &1)
      Agent.stop(agent)
      delete_owners!(Enum.map(owners, &Ecto.UUID.dump!/1))
      unboxed(fn -> Engram.ProdShape.recontract!(Repo, NotesPathContract) end)

      # Back, whatever the test dropped: every later module relies on it.
      unboxed(fn -> Engram.ProdShape.recontract!(Repo, NotesPathExpand) end)

      clear_ledger!()
      for [n, v] <- found, do: unboxed(fn -> :ok = DataMigrations.mark_done(n, v) end)
    end)

    :ok
  end

  @ledgers ["notes_path_contract" | for({n, _} <- NotesPathContract.prior(), do: n)]

  defp done_ledgers do
    unboxed(fn ->
      Repo.query!(
        "SELECT name, version FROM data_migrations " <>
          "WHERE name = ANY($1) AND completed_at IS NOT NULL",
        [@ledgers]
      ).rows
    end)
  end

  defp clear_ledger! do
    unboxed(fn ->
      Repo.query!("DELETE FROM data_migrations WHERE name = ANY($1)", [@ledgers])
    end)

    DataMigrations.reset_cache()
  end

  @names for {n, _} <- NotesPathContract.prior(), do: n

  # At the versions the step checks, so the found state is never rewritten.
  defp names_done! do
    for {n, v} <- NotesPathContract.prior(),
        do: unboxed(fn -> :ok = DataMigrations.mark_done(n, v) end)
  end

  defp names_open! do
    unboxed(fn ->
      Repo.query!("DELETE FROM data_migrations WHERE name = ANY($1)", [@names])
    end)

    DataMigrations.reset_cache()
  end

  defp run(opts \\ []),
    do: unboxed(fn -> BootStep.run_all(Repo, [NotesPathContract.step()], opts) end)

  defp index(name), do: unboxed(fn -> BootStep.index_state(%{repo: Repo}, name) end)

  defp columns do
    unboxed(fn ->
      Repo.query!(
        "SELECT column_name::text FROM information_schema.columns WHERE table_name = 'notes'"
      ).rows
      |> List.flatten()
    end)
  end

  defp ledger_done? do
    unboxed(fn ->
      Repo.query!(
        "SELECT completed_at IS NOT NULL FROM data_migrations WHERE name = 'notes_path_contract'"
      ).rows == [[true]]
    end)
  end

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

  defp delete_owners!(ids) do
    unboxed(fn ->
      for t <- ~w(notes folders vaults),
          do: Repo.query!("DELETE FROM #{t} WHERE user_id = ANY($1)", [ids])

      Repo.query!("DELETE FROM users WHERE id = ANY($1)", [ids])

      Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = ANY($1)", [
        Enum.map(ids, &Ecto.UUID.load!/1)
      ])
    end)
  end

  test "drops the live-path indexes and link-key columns, keeps the tombstone ones" do
    for i <- @dropped_indexes ++ @tombstone_indexes, do: assert(index(i) == :valid, i)

    assert [{"notes_path_contract", :done}] = run()

    for i <- @dropped_indexes, do: assert(index(i) == :absent, i)
    for i <- @tombstone_indexes, do: assert(index(i) == :valid, i)
    cols = columns()
    for c <- @dropped_columns, do: refute(c in cols, c)
    for c <- @tombstone_columns, do: assert(c in cols, c)
    assert ledger_done?()

    # Done: the next boot reads the ledger and runs nothing.
    assert [{"notes_path_contract", :skipped}] = run()
  end

  test "a write after the drop fires the rewritten trigger" do
    # The trigger derives `path_id` from a path, which only a keyed row has.
    Engram.Fixtures.keyed_writes!()
    note = committed_note!("A/x.md")
    assert [{"notes_path_contract", :done}] = run()

    %{rows: [[path_id?, digest?]]} =
      unboxed(fn ->
        Repo.query!(
          "UPDATE notes SET content_hash = 'ab', path_hmac = path_hmac WHERE id = $1 " <>
            "RETURNING path_id IS NOT NULL, content_digest = '\\xab'::bytea",
          [Ecto.UUID.dump!(note.id)]
        )
      end)

    assert path_id? and digest?
  end

  # The column ALTER needs ACCESS EXCLUSIVE on a hot table: a lock timeout
  # is retried inside the boot budget, not left for the next deploy.
  test "a lock timeout on the column drop is retried" do
    {ddl, [alter]} = Enum.split(NotesPathContract.statements(), -1)
    unboxed(fn -> Enum.each(ddl, &Repo.query!/1) end)
    parent = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.query!("LOCK TABLE notes IN ACCESS SHARE MODE")
            send(parent, :locked)
            Process.sleep(1_500)
          end)
        end)
      end)

    assert_receive :locked, 5_000

    log =
      capture_log(fn ->
        assert :ok =
                 unboxed(fn ->
                   Repo.query!("SET lock_timeout = '1s'")

                   try do
                     NotesPathContract.drop_columns(
                       %{repo: Repo, deadline: System.monotonic_time(:millisecond) + 15_000},
                       alter
                     )
                   after
                     Repo.query!("RESET lock_timeout")
                   end
                 end)
      end)

    Task.await(holder)
    assert log =~ "notes_path_contract column drop lock timeout attempt=1; retrying"
    for c <- @dropped_columns, do: refute(c in columns(), c)
  end

  test "rerun from a half-applied state finishes (every statement is idempotent)" do
    unboxed(fn ->
      Repo.query!("DROP INDEX notes_path_live")
      Repo.query!("ALTER TABLE notes DROP COLUMN path_len")
    end)

    assert [{"notes_path_contract", :done}] = run()
    for i <- @dropped_indexes, do: assert(index(i) == :absent, i)
  end

  test "defers, dropping nothing, while a live note has no name_key" do
    note = committed_note!("A/x.md")

    unboxed(fn ->
      Repo.query!("UPDATE notes SET name_stamp = NULL WHERE id = $1", [Ecto.UUID.dump!(note.id)])
    end)

    log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run() end)
    assert log =~ "notes_path_contract unkeyed=1"
    assert index("notes_path_live") == :valid
    assert "path_ci_hmac" in columns()
    refute ledger_done?()
  end

  # Why the drop needs no ledger for root folder references: the key trigger
  # leaves `name_key` NULL on a note with none, so the unkeyed count sees it.
  test "defers, dropping nothing, while a live note has no folder reference" do
    :ok = Engram.Fixtures.keyed_writes!()
    note = committed_note!("x.md")
    id = Ecto.UUID.dump!(note.id)
    :ok = Engram.LegacyNullRefs.allow_committed!(:unboxed)

    # Runs before the check goes back (LIFO): it was validated, so no NULL
    # may remain.
    on_exit(fn ->
      unboxed(fn ->
        Repo.query!("UPDATE notes SET folder_ref_id = vault_id WHERE id = $1", [id])
      end)
    end)

    unboxed(fn -> Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [id]) end)

    log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run() end)
    assert log =~ "notes_path_contract unkeyed=1"
    assert index("notes_path_live") == :valid
    refute ledger_done?()
  end

  test "defers, dropping nothing, without the name guard" do
    unboxed(fn -> Repo.query!("DROP INDEX #{NotesPathExpand.unique_index()}") end)

    log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run() end)
    assert log =~ "notes_path_contract name_guard=absent"
    assert index("notes_path_live") == :valid
  end

  test "the notes_path_contract flag off runs nothing" do
    path = Path.join(System.tmp_dir!(), "rel_op_flags_#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(%{"notes_path_contract" => false}))
    on_exit(fn -> File.rm(path) end)
    use_source({:file, path})

    assert [{"notes_path_contract", :disabled}] = run()
    assert index("notes_path_live") == :valid
  end

  test "the statements are the drops migration's, trigger first, columns last" do
    [function, trigger | rest] = NotesPathContract.statements()
    assert function =~ "CREATE OR REPLACE FUNCTION notes_derive_core_keys()"
    refute function =~ "path_ci_hmac"
    refute function =~ "path_length"
    assert trigger =~ "CREATE OR REPLACE TRIGGER notes_derive_core_keys"
    refute trigger =~ "path_ci_hmac"

    {drops, alters} = Enum.split_with(rest, &(&1 =~ "DROP INDEX CONCURRENTLY"))
    assert drops == Enum.map(@dropped_indexes, &"DROP INDEX CONCURRENTLY IF EXISTS #{&1}")
    # The four columns in ONE statement: one ACCESS EXCLUSIVE wait, not four.
    assert alters == [
             "ALTER TABLE notes " <>
               Enum.map_join(@dropped_columns, ", ", &"DROP COLUMN IF EXISTS #{&1}")
           ]
  end

  # No boot refusal (D1): an install whose name backfill or guard is not
  # done keeps its path keys; the step defers with a warning each boot and
  # the rest of boot carries on.
  describe "the name ledgers precondition" do
    test "open ledgers and a live note: the step defers, drops nothing, boot continues" do
      _ = committed_note!("A/x.md")
      names_open!()

      log =
        capture_log(fn ->
          assert [{"notes_path_contract", :deferred}] = run()
          # Boot continues: the full list runs to the end and returns. Less
          # R5's `chunks` drop and T2a's index drops, which would otherwise be
          # applied to the shared test DB (ChunksContractTest and
          # IndexContractTest run them and put them back).
          steps =
            Enum.reject(
              Engram.Release.boot_steps(),
              &(&1.name in ["chunks_contract", "index_contract"])
            )

          assert {"notes_path_contract", :deferred} =
                   List.keyfind(
                     unboxed(fn -> BootStep.run_all(Repo, steps) end),
                     "notes_path_contract",
                     0
                   )
        end)

      assert log =~ "notes_path_contract ledgers_open=note_name,note_name_key"
      assert index("notes_path_live") == :valid
      assert "path_ci_hmac" in columns()
      refute ledger_done?()

      # Once they close, the next boot drops.
      names_done!()
      assert [{"notes_path_contract", :done}] = run()
      assert index("notes_path_live") == :absent
    end

    # A rollback to N (0.100.0) reads the four columns in every note read:
    # below the floor the step defers on every install, a fresh one too.
    # The real floor now reaches the reads release, so the test config's
    # `:hold` stands in for a lower one.
    test "a held floor: the step defers and drops nothing" do
      Application.put_env(:engram, :contract_floors, :hold)

      log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run() end)

      assert log =~ "notes_path_contract floor_held"
      assert index("notes_path_live") == :valid
      assert "path_ci_hmac" in columns()
      refute ledger_done?()
    end

    test "the note_name_key ledger open: the step defers and drops nothing" do
      unboxed(fn -> :ok = DataMigrations.reopen(NoteNameKey.name(), NoteNameKey.version()) end)

      log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run() end)
      assert log =~ "notes_path_contract ledgers_open=note_name_key;"
      assert "path_ci_hmac" in columns()
      refute ledger_done?()
    end

    # The daily re-verify may reopen `note_name_key`. Before the drop that
    # turns names-only reads off (stored keys still answer); after it the
    # stored keys are gone, so the reopen must not send reads back to them.
    test "after the drop, a note_name_key reopen keeps names-only reads" do
      :ok = ServiceConfig.put_override(:path_contracted, :db)
      :ok = ServiceConfig.put_override(:path_write_gate, true)
      :ok = ServiceConfig.put_override(:note_name_key_ledger, :read)
      Location.forget_done("note_name_key")
      assert Location.names_only?()

      unboxed(fn -> :ok = DataMigrations.reopen(NoteNameKey.name(), NoteNameKey.version()) end)
      refute Location.names_only?()

      names_done!()
      assert [{"notes_path_contract", :done}] = run()
      unboxed(fn -> :ok = DataMigrations.reopen(NoteNameKey.name(), NoteNameKey.version()) end)
      assert Location.on?() and Location.names_only?()
    end

    # Release O keeps N's stored-key reads until the backfill is done, so a
    # fresh install's step waits for its runner too.
    test "open ledgers and no live note (a fresh install): the step defers" do
      names_open!()
      log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run() end)
      assert log =~ "notes_path_contract ledgers_open="
      assert index("notes_path_live") == :valid
    end
  end

  # No flags source, no operator: what a self-host's boots do by themselves.
  describe "a self-host with no flags source" do
    setup do
      assert Application.get_env(:engram, :service_flags) == nil

      unboxed(fn ->
        Repo.query!("DROP INDEX #{NotesPathExpand.unique_index()}")
        Repo.query!("DELETE FROM data_migrations WHERE name = 'notes_name_unique_build'")
      end)

      names_open!()
    end

    # The release's own list, less the two contracts other suites own.
    defp boot!(repo \\ Repo) do
      steps =
        Enum.reject(
          Engram.Release.boot_steps(),
          &(&1.name in ["chunks_contract", "index_contract"])
        )

      Map.new(unboxed(fn -> BootStep.run_all(repo, steps) end))
    end

    test "boot, the ledgers close, boot again: the notes table is on today's shape" do
      _ = committed_note!("A/x.md")

      capture_log(fn ->
        assert %{"notes_name_unique_build" => :done, "notes_path_contract" => :deferred} = boot!()
      end)

      assert index("notes_name_live") == :valid
      assert "path_ci_hmac" in columns()

      # The app's hourly runner, between the two boots.
      names_done!()

      assert %{"notes_name_unique_build" => :skipped, "notes_path_contract" => :done} = boot!()
      unboxed(fn -> assert :ok = Engram.ProdShape.assert_applied!(Repo) end)
      for i <- @dropped_indexes, do: assert(index(i) == :absent, i)

      # A third boot has nothing left to do.
      assert %{"notes_path_contract" => :skipped} = boot!()
    end

    # A note whose folder row disagrees with its stored path ("drift") has a
    # `name_key`, so no count sees it. It must stay readable: the boots leave
    # it at its folder row and name, with its text.
    test "a note whose folder row and stored path disagree is still there after the drop" do
      Engram.Fixtures.keyed_writes!()
      note = committed_note!("A/x.md")
      user = unboxed(fn -> Repo.get!(Engram.Accounts.User, note.user_id) end)
      {:ok, vault} = unboxed(fn -> Engram.Vaults.get_vault(user, note.vault_id) end)

      {:ok, other} =
        unboxed(fn ->
          Engram.Notes.upsert_note(user, vault, %{"path" => "Z/z.md", "content" => "z"},
            actor: "api"
          )
        end)

      unboxed(fn ->
        Repo.query!("UPDATE notes SET folder_ref_id = $2 WHERE id = $1", [
          Ecto.UUID.dump!(note.id),
          Ecto.UUID.dump!(other.folder_ref_id)
        ])
      end)

      names_done!()
      assert %{"notes_path_contract" => :done} = boot!()

      :ok = ServiceConfig.put_override(:path_contracted, :db)
      assert Location.names_only?()
      assert {:ok, found} = unboxed(fn -> Engram.Notes.get_note(user, vault, "Z/x.md") end)
      assert {found.id, found.path, found.content} == {note.id, "Z/x.md", "x"}
    end
  end

  # FORCE RLS filters a migrator that owns the tables but is no superuser: its
  # counts read 0 rows whatever is there, which must never pass for "none".
  describe "a self-host whose one login is filtered by row security" do
    setup do: Engram.RlsMigratorRepo.own_notes!()

    defp run_restricted,
      do: unboxed(fn -> BootStep.run_all(Engram.RlsMigratorRepo, [NotesPathContract.step()]) end)

    defp stamp!(note, stamp) do
      unboxed(fn ->
        Repo.query!("UPDATE notes SET name_stamp = $2 WHERE id = $1", [
          Ecto.UUID.dump!(note.id),
          stamp
        ])
      end)
    end

    test "an unkeyed note it cannot see still holds the drop" do
      stamp!(committed_note!("A/x.md"), nil)

      log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run_restricted() end)

      assert log =~ "row security hides rows of notes"
      assert index("notes_path_live") == :valid
      assert "path_ci_hmac" in columns()
      refute ledger_done?()
    end

    # The same login with a maintenance credential counts every tenant.
    test "with the maintenance pool the count is real, and then the drop runs" do
      Engram.Test.MaintenancePool.start!()
      note = committed_note!("A/x.md")

      %{name_stamp: stamp} =
        unboxed(fn -> Repo.get!(Engram.Notes.Note, note.id, skip_tenant_check: true) end)

      stamp!(note, nil)

      log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run_restricted() end)
      assert log =~ "notes_path_contract unkeyed=1"

      stamp!(note, stamp)
      assert [{"notes_path_contract", :done}] = run_restricted()
      refute "path_ci_hmac" in columns()
    end

    # MAINTENANCE_DATABASE_URL pointed at a login with no `maintenance_all`.
    test "a maintenance pool that is filtered too holds the drop" do
      Engram.Test.MaintenancePool.start!(role: :filtered)

      stamp!(committed_note!("A/x.md"), nil)

      log = capture_log(fn -> assert [{"notes_path_contract", :deferred}] = run_restricted() end)
      assert log =~ "row security hides rows of notes"
      assert "path_ci_hmac" in columns()
    end
  end
end
