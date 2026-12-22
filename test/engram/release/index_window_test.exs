defmodule Engram.Release.IndexWindowTest do
  @moduledoc """
  `Engram.Release.IndexWindow`: the index steps of the owner-login one-off.
  Runs unboxed (CONCURRENTLY cannot run in a transaction). A REINDEX leaves
  the same index under the same name, so the shared test DB keeps its shape;
  each test removes its ledger rows and any invalid copy.
  """
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.DataMigrations
  alias Engram.Release
  alias Engram.Release.IndexWindow
  alias Engram.Release.NotesRepack
  alias Engram.Repo

  @step "reindex_c3"
  @indexes ~w(note_attrs_vault_id_key_id_h_index note_links_pkey
              note_links_source_note_id_position_index note_attrs_pkey
              note_links_link_keys_stale_index attachments_link_keys_stale_index)
  @gib 1024 * 1024 * 1024
  @fast [tick_ms: 50, cleanup_lock_ms: 300]

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp clean! do
    unboxed(fn ->
      Repo.query!("DELETE FROM data_migrations WHERE name LIKE 'reindex_c3%'")
      for n <- invalid(), do: Repo.query!("DROP INDEX CONCURRENTLY IF EXISTS #{n}")
    end)

    DataMigrations.reset_cache()
  end

  setup do
    clean!()
    on_exit(&clean!/0)
    :ok
  end

  defp run(steps, opts \\ []) do
    defaults = [
      steps: steps,
      flag: flags(fn -> true end),
      free_bytes: fn -> {:ok, 100 * @gib} end
    ]

    opts = Keyword.merge(defaults ++ @fast, opts)
    unboxed(fn -> IndexWindow.run(Repo, opts) end)
  end

  # The step's switch from `step`, the abort flag from `abort`.
  defp flags(step, abort \\ fn -> :absent end) do
    fn
      :index_window_abort -> abort.()
      :reindex_c3 -> step.()
    end
  end

  # Runs inside `unboxed/1`.
  defp invalid do
    Repo.query!(
      "SELECT c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid " <>
        "WHERE NOT i.indisvalid AND c.relname ~ '_cc(new|old)[0-9]*$' ORDER BY 1"
    ).rows
    |> List.flatten()
  end

  defp filenodes do
    unboxed(fn ->
      for i <- @indexes, into: %{} do
        %{rows: [[node]]} =
          Repo.query!("SELECT pg_relation_filenode(to_regclass($1))", ["public." <> i])

        {i, node}
      end
    end)
  end

  defp ledger do
    unboxed(fn ->
      Repo.query!(
        "SELECT name FROM data_migrations WHERE name LIKE 'reindex_c3%' " <>
          "AND completed_at IS NOT NULL ORDER BY 1"
      ).rows
      |> List.flatten()
    end)
  end

  # `first` for the first `n` reads, then `later`.
  defp switch_after(n, first, later) do
    counter = :counters.new(1, [])

    fn ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) <= n, do: first, else: later
    end
  end

  defp true_times(n), do: flags(switch_after(n, true, false))

  # Runs `fun` while another session holds a write lock on `table`, which a
  # CONCURRENTLY build has to wait for.
  defp while_locked(table, fun) do
    Release.with_lock_session(Repo.config(), fn conn ->
      Postgrex.query!(conn, "BEGIN", [])
      Postgrex.query!(conn, "LOCK TABLE #{table} IN ROW EXCLUSIVE MODE", [])
      result = fun.(conn)
      Postgrex.query!(conn, "ROLLBACK", [])
      result
    end)
  end

  # A run cancelled for real: the abort flag goes on once the build's invalid
  # copy exists, the step's switch staying true. The holder also blocks the
  # final drop, so the copy survives.
  defp run_cancelled(conn, opts \\ []) do
    building? = fn ->
      Postgrex.query!(
        conn,
        "SELECT count(*) FROM pg_class WHERE relname ~ '^note_attrs.*_ccnew'",
        []
      ).rows != [[0]]
    end

    run([@step], [flag: flags(fn -> true end, building?)] ++ opts)
  end

  # Ends the holder's transaction once the build's copy exists and no REINDEX
  # is running any more.
  defp release_after_cancel(conn) do
    # A transaction keeps its first view of pg_stat_activity otherwise.
    Postgrex.query!(conn, "SELECT pg_stat_clear_snapshot()", [])

    %{rows: [[cancelled]]} =
      Postgrex.query!(
        conn,
        "SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname ~ '^note_attrs.*_ccnew') AND NOT EXISTS " <>
          "(SELECT 1 FROM pg_stat_activity WHERE datname = current_database() " <>
          "AND state = 'active' AND query LIKE 'REINDEX INDEX CONCURRENTLY%')",
        []
      )

    if cancelled do
      Postgrex.query!(conn, "ROLLBACK", [])
    else
      Process.sleep(20)
      release_after_cancel(conn)
    end
  end

  # Runs inside `unboxed/1`.
  defp mark_valid(index, valid) do
    Repo.query!(
      "UPDATE pg_index SET indisvalid = $2 WHERE indexrelid = to_regclass($1::text)",
      ["public." <> index, valid]
    )
  end

  test "C3 is exactly the six planned indexes" do
    assert IndexWindow.c3_indexes() == @indexes
  end

  test "a selected step rebuilds every C3 index and closes its ledger" do
    before = filenodes()

    assert run([@step]) == [{@step, :done}]

    now = filenodes()
    for i <- @indexes, do: assert(now[i] != before[i], "#{i} was not rebuilt")
    assert unboxed(&invalid/0) == []
    assert @step in ledger()
  end

  test "a rerun after done rebuilds nothing" do
    assert run([@step]) == [{@step, :done}]
    before = filenodes()
    assert run([@step]) == [{@step, :skipped}]
    assert filenodes() == before
  end

  test "an unselected step never runs, whatever its flag says" do
    before = filenodes()
    assert run([]) == []
    assert filenodes() == before
    assert ledger() == []
  end

  test "a selected step whose flag is off, absent or unreadable does not run" do
    before = filenodes()

    for {value, result} <- [
          {false, :disabled},
          {:absent, :disabled},
          {:unreadable, {:error, :flag_unreadable}}
        ] do
      capture_log(fn ->
        assert run([@step], flag: flags(fn -> value end)) == [{@step, result}]
      end)
    end

    assert filenodes() == before
    assert ledger() == []
  end

  test "the abort flag wins over a true switch at the start" do
    before = filenodes()

    capture_log(fn ->
      assert run([@step], flag: flags(fn -> true end, fn -> true end)) ==
               [{@step, {:error, :abort_flag}}]
    end)

    assert filenodes() == before
  end

  test "an abort flag that is false stops nothing" do
    assert run([@step], flag: flags(fn -> true end, fn -> false end)) == [{@step, :done}]
  end

  test "the abort flag going on between indexes stops before the next one" do
    before = filenodes()
    abort = switch_after(3, :absent, true)

    capture_log(fn ->
      assert run([@step], flag: flags(fn -> true end, abort), tick_ms: 60_000) ==
               [{@step, {:error, :abort_flag}}]
    end)

    now = filenodes()
    [a, b | rest] = @indexes
    assert now[a] != before[a] and now[b] != before[b]
    for i <- rest, do: assert(now[i] == before[i])
  end

  test "a flag that turns unreadable between indexes starts no further index" do
    before = filenodes()

    # Reads 1 to 3 cover the step and the first two indexes.
    capture_log(fn ->
      assert run([@step],
               flag: flags(switch_after(3, true, :unreadable)),
               tick_ms: 60_000
             ) == [{@step, {:error, :flag_unreadable}}]
    end)

    now = filenodes()
    [a, b | rest] = @indexes
    assert now[a] != before[a] and now[b] != before[b]
    for i <- rest, do: assert(now[i] == before[i])
    refute @step in ledger()
  end

  test "low or unknown free storage stops before the next index" do
    before = filenodes()
    low = NotesRepack.need_bytes(0) - 1

    log =
      capture_log(fn ->
        assert [{@step, {:error, {:low_disk, ^low, _need}}}] =
                 run([@step], free_bytes: fn -> {:ok, low} end)

        assert run([@step], free_bytes: fn -> {:error, :no_datapoints} end) ==
                 [{@step, {:error, :no_datapoints}}]
      end)

    assert log =~ ~r/index_window aborted reason=low_disk free_bytes=\d+ need_bytes=\d+/
    assert filenodes() == before

    # Read before each index, not once per run.
    capture_log(fn ->
      assert [{@step, {:error, {:low_disk, ^low, _need}}}] =
               run([@step], free_bytes: switch_after(1, {:ok, 100 * @gib}, {:ok, low}))
    end)

    assert ledger() == ["reindex_c3/note_attrs_vault_id_key_id_h_index"]
  end

  test "only an index the catalog calls valid counts as rebuilt" do
    assert IndexWindow.verdict(:valid, 100, 60) == :smaller
    assert IndexWindow.verdict(:valid, 100, 100) == :not_smaller
    assert IndexWindow.verdict(:invalid, 100, 60) == :not_valid
    assert IndexWindow.verdict(:absent, 100, nil) == :not_valid
  end

  test "an unknown step is refused before anything runs" do
    before = filenodes()

    capture_log(fn ->
      assert run([@step, "drop_everything"]) == {:error, {:unknown_steps, ["drop_everything"]}}
    end)

    assert filenodes() == before
  end

  test "the flag going false between indexes stops there; the rerun resumes" do
    before = filenodes()

    # Read 1 starts the step, reads 2 and 3 precede the first two indexes.
    # A long tick keeps the watcher from spending reads.
    capture_log(fn ->
      assert run([@step], flag: true_times(3), tick_ms: 60_000) ==
               [{@step, {:error, :flag_off}}]
    end)

    middle = filenodes()
    [a, b | rest] = @indexes
    assert middle[a] != before[a] and middle[b] != before[b]
    for i <- rest, do: assert(middle[i] == before[i])
    refute @step in ledger()

    assert run([@step]) == [{@step, :done}]
    last = filenodes()
    assert last[a] == middle[a] and last[b] == middle[b], "a finished index was rebuilt again"
    for i <- rest, do: assert(last[i] != middle[i])
  end

  test "a REINDEX cancelled mid-build leaves an invalid copy, and the retry removes it first" do
    before = filenodes()
    [first | _] = @indexes

    log =
      capture_log(fn ->
        # The holder also blocks the drop, so the leftover survives this run.
        result = while_locked("note_attrs", &run_cancelled/1)
        assert result == [{@step, {:error, :abort_flag}}]
      end)

    assert log =~ "aborted reason=:abort_flag"
    assert [leftover] = unboxed(&invalid/0)
    assert leftover == first <> "_ccnew"
    assert filenodes() == before, "the original index must stay in place"

    log = capture_log(fn -> assert run([@step]) == [{@step, :done}] end)
    assert log =~ "dropped invalid #{leftover}"
    assert unboxed(&invalid/0) == []
  end

  test "a run with no step selected still removes a dead run's invalid copy" do
    capture_log(fn ->
      while_locked("note_attrs", &run_cancelled/1)
    end)

    assert [_] = unboxed(&invalid/0)
    capture_log(fn -> assert run([]) == [] end)
    assert unboxed(&invalid/0) == []
  end

  # Stand-ins with a REINDEX leftover's name; the catalog is marked by hand.
  # `clean!/0` drops whatever is left.
  defp fake_copies(names) do
    unboxed(fn ->
      for name <- names do
        Repo.query!("CREATE INDEX #{name} ON note_links (id)")
        mark_valid(name, false)
      end
    end)
  end

  test "an invalid copy of any index this run had started is dropped, no other index's is" do
    copies = Enum.map(@indexes, &(&1 <> "_ccnew"))
    other = "window_test_other_ccnew"
    fake_copies([other | copies])
    unboxed(fn -> for i <- @indexes, do: DataMigrations.note_open("#{@step}/#{i}", 1) end)

    log = capture_log(fn -> assert run([]) == [] end)
    assert log =~ "leftover copies ours=#{Enum.join(copies, ",")} other=none"
    assert unboxed(&invalid/0) == [other]
  end

  test "a run with no step selected drops nothing when no build was ever started" do
    copies = Enum.map(@indexes, &(&1 <> "_ccold"))
    fake_copies(copies)

    log = capture_log(fn -> assert run([]) == [] end)
    assert log =~ "leftover copies ours=none other=#{Enum.join(copies, ",")}"
    refute log =~ "dropped invalid"
    assert unboxed(&invalid/0) == Enum.sort(copies)
    assert ledger() == []
  end

  test "a copy this command did not make stops that index's build and stays" do
    before = filenodes()
    [first | _] = @indexes
    copy = first <> "_ccnew"
    fake_copies([copy])

    capture_log(fn ->
      assert run([@step]) == [{@step, {:error, {:copy_not_ours, copy}}}]
    end)

    assert unboxed(&invalid/0) == [copy]
    assert filenodes() == before

    # A second run must not take it for its own either.
    capture_log(fn -> assert run([]) == [] end)
    assert unboxed(&invalid/0) == [copy]
  end

  test "a finished index's record no longer claims a copy" do
    [first | _] = @indexes
    assert run([@step]) == [{@step, :done}]
    fake_copies([first <> "_ccnew"])

    capture_log(fn -> assert run([]) == [] end)
    assert unboxed(&invalid/0) == [first <> "_ccnew"]
  end

  test "a cancelled run drops its own invalid copy before it ends" do
    before = filenodes()

    while_locked("note_attrs", fn conn ->
      # Lets go of the table only once the build is cancelled, so the run's
      # last drop can finish and no later run is needed.
      release = Task.async(fn -> release_after_cancel(conn) end)

      log =
        capture_log(fn ->
          assert run_cancelled(conn, cleanup_lock_ms: 20_000) == [{@step, {:error, :abort_flag}}]
        end)

      Task.await(release, 30_000)
      assert log =~ "dropped invalid note_attrs_vault_id_key_id_h_index_ccnew"
    end)

    assert unboxed(&invalid/0) == []
    assert filenodes() == before
  end

  test "cleanup and build each run under their own lock and statement limits" do
    test = self()

    limits = fn phase ->
      %{rows: [[lock, statement]]} =
        Repo.query!(
          "SELECT current_setting('lock_timeout'), current_setting('statement_timeout')"
        )

      send(test, {phase, lock, statement})
    end

    # Both seams run on the run's own session: the step's first flag read
    # follows the cleanup, the second disk check follows the first build. The
    # long tick keeps the watcher, a process without that session, from reading.
    step = fn ->
      limits.(:flag)
      true
    end

    free = fn ->
      limits.(:disk)
      {:ok, 100 * @gib}
    end

    assert run([@step], flag: flags(step), free_bytes: free, tick_ms: 60_000) ==
             [{@step, :done}]

    assert_received {:flag, "300ms", "2min"}
    assert_received {:disk, "300ms", "2min"}
    assert_received {:disk, "5min", "30min"}
  end

  test "an index the catalog calls invalid after its build keeps the ledger open" do
    [first | _] = @indexes

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!("DROP EVENT TRIGGER IF EXISTS index_window_test_invalid")
        Repo.query!("DROP FUNCTION IF EXISTS public.index_window_test_invalid()")
        mark_valid(first, true)
      end)
    end)

    unboxed(fn ->
      Repo.query!("""
      CREATE FUNCTION public.index_window_test_invalid() RETURNS event_trigger
      LANGUAGE plpgsql AS $$ BEGIN
        UPDATE pg_index SET indisvalid = false WHERE indexrelid = 'public.#{first}'::regclass;
      END $$
      """)

      Repo.query!(
        "CREATE EVENT TRIGGER index_window_test_invalid ON ddl_command_end " <>
          "WHEN TAG IN ('REINDEX') EXECUTE FUNCTION public.index_window_test_invalid()"
      )
    end)

    capture_log(fn ->
      assert run([@step]) == [{@step, {:error, {:not_valid, first}}}]
    end)

    assert ledger() == []
  end

  test "a leftover that cannot be dropped stops the run before a new build" do
    capture_log(fn ->
      while_locked("note_attrs", fn conn ->
        run_cancelled(conn)
        assert {:error, {:cleanup, _}} = run([@step])
      end)
    end)

    assert [_] = unboxed(&invalid/0)
  end

  test "a leftover's drop is bounded as a whole, not only per lock wait" do
    capture_log(fn ->
      while_locked("note_attrs", fn conn ->
        run_cancelled(conn)
        started = System.monotonic_time(:millisecond)

        assert {:error, {:cleanup, _}} =
                 run([], cleanup_lock_ms: 20_000, cleanup_statement_ms: 300)

        assert System.monotonic_time(:millisecond) - started < 10_000
      end)
    end)
  end

  test "it shares the repack's lock, so a repack, a deploy's migrations and it never overlap" do
    before = filenodes()

    Release.with_lock_session(Repo.config(), fn conn ->
      Postgrex.query!(conn, "SELECT pg_advisory_lock($1)", [NotesRepack.lock_key()])
      assert run([@step]) == :busy
    end)

    assert filenodes() == before
  end

  test "exit 0 only when every selected step is done, now or before" do
    assert IndexWindow.exit_code([]) == 0
    assert IndexWindow.exit_code([{"a", :done}, {"b", :skipped}]) == 0
    assert IndexWindow.exit_code([{"a", :done}, {"b", :disabled}]) == 1
    assert IndexWindow.exit_code([{"a", {:error, :flag_off}}]) == 1
    assert IndexWindow.exit_code(:busy) == 1
    assert IndexWindow.exit_code({:error, {:unknown_steps, ["x"]}}) == 1
  end

  test "no index step runs at boot" do
    boot = Enum.map(Release.boot_steps(), & &1.name)
    for name <- IndexWindow.step_names(), do: refute(name in boot)
  end
end
