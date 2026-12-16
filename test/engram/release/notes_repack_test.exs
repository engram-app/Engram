defmodule Engram.Release.NotesRepackTest do
  @moduledoc """
  `Engram.Release.NotesRepack`: the one-off `pg_repack` of `notes`. Runs
  unboxed (its DDL commits), so each test leaves `notes` FORCE'd, without
  the extension and without a ledger row.

  The watchdog and abort paths run against a fake client (a shell script)
  with injected probes: no real waits, no pg_repack needed. The real client
  run is tagged `:pg_repack` (excluded unless PG_REPACK_TESTS=1, verify.yml
  `pg-repack`): neither CI's default Postgres nor the dev box has the
  extension or the binary.
  """
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Release
  alias Engram.Release.NotesRepack
  alias Engram.Repo

  @gib 1024 * 1024 * 1024
  @on [flag: &__MODULE__.flag_true/0]

  # 4 KB of random bytes from the row id: out of line, not compressible.
  @random_4k "decode((SELECT string_agg(md5(random()::text || g::text || id::text), '') " <>
               "FROM generate_series(1, 128) g), 'hex')"

  def flag_true, do: true

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp clean! do
    unboxed(fn ->
      for table <- NotesRepack.tables() do
        Repo.query!("DELETE FROM data_migrations WHERE name = $1", [NotesRepack.name(table)])
        Repo.query!("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      end
    end)

    Engram.DataMigrations.reset_cache()
  end

  setup do
    clean!()
    on_exit(&clean!/0)
    :ok
  end

  defp run(opts), do: unboxed(fn -> NotesRepack.run(Repo, opts) end)

  # nil (no row) or completed?
  defp ledger(name \\ NotesRepack.name()) do
    unboxed(fn ->
      case Repo.query!(
             "SELECT completed_at IS NOT NULL FROM data_migrations WHERE name = $1",
             [name]
           ).rows do
        [] -> nil
        [[done]] -> done
      end
    end)
  end

  defp forced?(table \\ "notes") do
    unboxed(fn ->
      %{rows: [[f]]} =
        Repo.query!("SELECT relforcerowsecurity FROM pg_class WHERE oid = to_regclass($1)", [
          "public." <> table
        ])

      f
    end)
  end

  defp no_force!(table \\ "notes"),
    do: unboxed(fn -> Repo.query!("ALTER TABLE #{table} NO FORCE ROW LEVEL SECURITY") end)

  defp extension? do
    unboxed(fn ->
      Repo.query!("SELECT 1 FROM pg_extension WHERE extname = 'pg_repack'").rows != []
    end)
  end

  defp free(bytes) do
    test = self()

    fn ->
      send(test, :free_read)
      bytes
    end
  end

  # A fun returning `values` one per call, then the last one forever.
  defp seq(values) do
    key = make_ref()

    fn ->
      case Process.get(key, values) do
        [v] ->
          v

        [v | rest] ->
          Process.put(key, rest)
          v
      end
    end
  end

  # Another session holding `key` as a session advisory lock until released.
  defp hold_lock!(key) do
    {:ok, conn} = Release.lock_session(Repo.config())
    %{rows: [[true]]} = Postgrex.query!(conn, "SELECT pg_try_advisory_lock($1)", [key])
    on_exit(fn -> stop(conn) end)
    conn
  end

  # The session is linked to the test process, so by on_exit it may be gone.
  defp stop(conn) do
    GenServer.stop(conn)
  catch
    :exit, _ -> :ok
  end

  defp repack_named_session!(database) do
    {:ok, conn} =
      Postgrex.start_link(
        Keyword.merge(Keyword.drop(Repo.config(), [:pool, :pool_size]),
          database: database,
          parameters: [application_name: "pg_repack"],
          backoff_type: :stop
        )
      )

    Process.unlink(conn)
    on_exit(fn -> stop(conn) end)
    conn
  end

  defp session?(pid) do
    unboxed(fn ->
      Repo.query!("SELECT 1 FROM pg_stat_activity WHERE pid = $1", [pid]).rows != []
    end)
  end

  describe "pure parts" do
    test "need is the worst-case peak (copy + its WAL) + the abort line + the margin" do
      assert NotesRepack.abort_free_bytes() == 3 * @gib
      assert NotesRepack.margin_bytes() == div(@gib, 4)
      assert NotesRepack.peak_bytes(1_000) == 2_150

      assert NotesRepack.need_bytes(1_000) ==
               2_150 + NotesRepack.abort_free_bytes() + NotesRepack.margin_bytes()
    end

    test "min_datapoint takes the smallest Minimum, and none is an error" do
      xml = """
      <GetMetricStatisticsResponse><GetMetricStatisticsResult><Datapoints>
      <member><Minimum>6.1E9</Minimum></member>
      <member><Minimum>5712345678.0</Minimum></member>
      </Datapoints></GetMetricStatisticsResult></GetMetricStatisticsResponse>
      """

      assert NotesRepack.min_datapoint(xml) == {:ok, 5_712_345_678}

      assert NotesRepack.min_datapoint("<r><Datapoints></Datapoints></r>") ==
               {:error, :no_datapoints}
    end

    test "the client gets the repo's login through libpq env, never argv" do
      env =
        NotesRepack.pg_env(
          hostname: "db",
          port: 5432,
          username: "u",
          password: "p",
          database: "d",
          ssl: [verify: :verify_peer]
        )
        |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)

      assert env["PGPASSWORD"] == "p"
      assert env["PGSSLMODE"] == "verify-full"
      assert env["PGOPTIONS"] == "-c row_security=off"
    end

    test "verify-full hands the client the repo's CA file, else the OS store" do
      root = fn ssl ->
        [hostname: "db", ssl: ssl]
        |> NotesRepack.pg_env()
        |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)
        |> Map.get("PGSSLROOTCERT")
      end

      assert root.(verify: :verify_peer, cacertfile: "/app/certs/rds-global-bundle.pem") ==
               "/app/certs/rds-global-bundle.pem"

      assert root.(verify: :verify_peer, cacerts: []) == "/etc/ssl/certs/ca-certificates.crt"
    end

    test "the client's ERROR and WARNING lines keep their level" do
      assert NotesRepack.client_level("ERROR: query failed: ERROR: permission denied") == :error
      assert NotesRepack.client_level("WARNING: the table has a trigger") == :warning

      assert NotesRepack.client_level(
               "NOTICE: Waiting for 1 transactions to finish. First PID: 7"
             ) ==
               :warning

      assert NotesRepack.client_level(~s(INFO: repacking table "public.notes")) == :info
    end

    test "exit 0 only for what the launching push asked: done for true, disabled otherwise" do
      assert NotesRepack.exit_code("true", :done) == 0
      assert NotesRepack.exit_code("false", :disabled) == 0
      assert NotesRepack.exit_code("absent", :disabled) == 0

      for r <- [:skipped, :busy, :disabled, {:error, :flag_unreadable}, {:error, :flag_off}] do
        assert NotesRepack.exit_code("true", r) == 1, "#{inspect(r)}"
      end

      assert NotesRepack.exit_code("false", :busy) == 1
      assert NotesRepack.exit_code("false", {:error, :flag_unreadable}) == 1
    end
  end

  # The DataCase tag the real run needs: with `sandbox: false` this test
  # owns no sandbox connection, so it holds no transaction open.
  @tag sandbox: false
  test "the sandbox: false tag leaves the test without a sandbox transaction" do
    assert_raise DBConnection.OwnershipError, fn -> Repo.query!("SELECT 1") end
    assert unboxed(fn -> Repo.query!("SELECT 1").rows end) == [[1]]
  end

  describe "the flag" do
    test "absent or false does nothing" do
      for value <- [:absent, false] do
        assert run(
                 flag: fn -> value end,
                 free_bytes: free({:ok, 100 * @gib}),
                 pg_repack: "/nonexistent"
               ) ==
                 :disabled

        refute_received :free_read
      end

      assert ledger() == nil
      assert forced?()
      refute extension?()
    end

    test "unreadable is an error, not a quiet no-op" do
      capture_log(fn ->
        assert run(flag: fn -> :unreadable end, free_bytes: free({:ok, 100 * @gib})) ==
                 {:error, :flag_unreadable}
      end)

      refute_received :free_read
      assert ledger() == nil
    end
  end

  describe "the disk pre-check" do
    @est 2 * @gib

    test "one byte under need_bytes aborts, touches nothing, restores FORCE" do
      need = NotesRepack.need_bytes(@est)

      log =
        capture_log(fn ->
          assert {:error, {:low_disk, free, ^need}} =
                   run(@on ++ [estimate: {:ok, @est}, free_bytes: free({:ok, need - 1})])

          assert free == need - 1
        end)

      assert log =~
               ~r/\[error\].*notes_repack aborted reason=low_disk free_bytes=\d+ need_bytes=\d+/

      assert ledger() == nil
      assert forced?()
      refute extension?()
    end

    test "exactly need_bytes passes it (the next gate, install, stops this run)" do
      need = NotesRepack.need_bytes(@est)

      capture_log(fn ->
        assert run(
                 @on ++
                   [
                     estimate: {:ok, @est},
                     free_bytes: free({:ok, need}),
                     install: fn _ -> {:error, :past_disk_check} end
                   ]
               ) == {:error, :past_disk_check}
      end)

      assert forced?()
    end

    test "unknown free storage is an abort, never a guess" do
      capture_log(fn ->
        assert run(@on ++ [free_bytes: free({:error, :no_datapoints}), pg_repack: "/nonexistent"]) ==
                 {:error, :no_datapoints}
      end)

      assert ledger() == nil
      assert forced?()
    end

    test "the real version check runs after it (no extension here: mismatch)" do
      capture_log(fn ->
        assert {:error, {:version_mismatch, _}} =
                 run(@on ++ [free_bytes: free({:ok, 100 * @gib}), pg_repack: "/nonexistent"])
      end)
    end
  end

  describe "the ledger" do
    test "a done run never runs again" do
      unboxed(fn ->
        Engram.DataMigrations.mark_done(NotesRepack.name(), NotesRepack.version())
      end)

      assert run(@on ++ [free_bytes: free({:ok, 100 * @gib}), pg_repack: "/nonexistent"]) ==
               :skipped

      refute_received :free_read
    end
  end

  # A fake client: logs its pid, then waits. `int` is what it does on SIGINT.
  defp fake_client!(int) do
    dir = Path.join(System.tmp_dir!(), "fake_repack_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    mark = Path.join(dir, "mark")
    exe = Path.join(dir, "pg_repack")

    trap =
      case int do
        :cleanup -> "trap 'echo INT >> #{mark}; exit 1' INT"
        :ignore -> "trap '' INT"
        {:exit_after_ms, ms} -> "sleep #{ms / 1000}; exit 3"
      end

    File.write!(exe, """
    #!/bin/sh
    echo $$ > #{mark}.pid
    echo "$@" > #{mark}.args
    echo 'INFO: repacking table "public.notes"'
    #{trap}
    while :; do sleep 0.02; done
    """)

    File.chmod!(exe, 0o755)
    %{exe: exe, mark: mark}
  end

  defp os_alive?(pid),
    do:
      match?(
        {_, 0},
        System.cmd("sh", ["-c", "kill -0 #{pid}"],
          stderr_to_stdout: true,
          env: [{"DATABASE_URL", nil}]
        )
      )

  # The run up to the client with every gate passed, the watchdog ticking
  # every 20 ms, and nothing real installed.
  defp watched(fake, opts) do
    [
      flag: &flag_true/0,
      estimate: {:ok, @gib},
      free_bytes: free({:ok, 100 * @gib}),
      local_probe: fn _ -> %{db: 0, wal: 0, copy: 0} end,
      install: fn _ -> :ok end,
      pg_repack: fake.exe,
      tick_ms: 20,
      kill_after_ms: 2_000
    ]
    |> Keyword.merge(opts)
  end

  describe "the watchdog" do
    test "the flag going false mid-run SIGINTs the client and cleans up" do
      fake = fake_client!(:cleanup)

      capture_log(fn ->
        assert run(watched(fake, flag: seq([true, true, false]))) == {:error, :flag_off}
      end)

      assert File.read!(fake.mark) == "INT\n"
      refute os_alive?(String.trim(File.read!(fake.mark <> ".pid")))
      assert forced?()
      refute extension?()
      assert ledger() == nil
    end

    test "a client that ignores SIGINT is killed after kill_after_ms" do
      fake = fake_client!(:ignore)

      log =
        capture_log(fn ->
          assert run(watched(fake, max_run_ms: 0, kill_after_ms: 100)) == {:error, :max_runtime}
        end)

      assert log =~ "client ignored SIGINT for 100 ms; killing it"
      refute os_alive?(String.trim(File.read!(fake.mark <> ".pid")))
      assert forced?()
    end

    test "CloudWatch dropping under the abort line aborts" do
      fake = fake_client!(:cleanup)
      low = NotesRepack.abort_free_bytes() - 1

      capture_log(fn ->
        assert run(watched(fake, free_bytes: seq([{:ok, 100 * @gib}, {:ok, low}]))) ==
                 {:error, {:low_disk_during_run, low}}
      end)

      assert forced?()
    end

    test "the database's own growth aborts while CloudWatch still lags" do
      fake = fake_client!(:cleanup)
      start = 6 * @gib
      grown = start - NotesRepack.abort_free_bytes() + 1

      probe = seq([%{db: 0, wal: 0, copy: 0}, %{db: grown, wal: 0, copy: 0}])

      capture_log(fn ->
        assert {:error, {:low_disk_during_run, free}} =
                 run(
                   watched(fake,
                     free_bytes: free({:ok, start}),
                     estimate: {:ok, 0},
                     local_probe: fn _ -> probe.() end
                   )
                 )

        assert free < NotesRepack.abort_free_bytes()
      end)
    end

    test "three unknown CloudWatch readings in a row abort" do
      fake = fake_client!(:cleanup)

      capture_log(fn ->
        assert run(watched(fake, free_bytes: seq([{:ok, 100 * @gib}, {:error, :no_datapoints}]))) ==
                 {:error, :free_storage_unknown}
      end)
    end

    test "a copy past the estimate does not abort while free disk is above the floor" do
      fake = fake_client!(:cleanup)

      capture_log(fn ->
        assert run(
                 watched(fake,
                   local_probe: fn _ -> %{db: 0, wal: 0, copy: 2 * @gib} end,
                   flag: seq([true, true, true, false])
                 )
               ) == {:error, :flag_off}
      end)
    end

    test "free disk exactly at the 3 GiB floor keeps running; one byte under aborts" do
      assert NotesRepack.abort_free_bytes() == 3 * @gib
      floor = NotesRepack.abort_free_bytes()
      fake = fake_client!(:cleanup)

      capture_log(fn ->
        assert run(
                 watched(fake,
                   free_bytes: seq([{:ok, 100 * @gib}, {:ok, floor}]),
                   flag: seq([true, true, true, false])
                 )
               ) == {:error, :flag_off}
      end)

      fake = fake_client!(:cleanup)

      capture_log(fn ->
        assert run(watched(fake, free_bytes: seq([{:ok, 100 * @gib}, {:ok, floor - 1}]))) ==
                 {:error, {:low_disk_during_run, floor - 1}}
      end)
    end

    test "the 3 h ceiling aborts" do
      fake = fake_client!(:cleanup)

      capture_log(fn ->
        assert run(watched(fake, max_run_ms: 0)) == {:error, :max_runtime}
      end)

      assert File.read!(fake.mark) == "INT\n"
    end

    test "a swap that committed counts even if the client then errors" do
      # The probe's first call (the run's baseline, just before the client
      # starts) rewrites notes: a new relfilenode, as a swap leaves. The
      # client then exits 3.
      fake = fake_client!({:exit_after_ms, 300})
      rewrite = seq([:rewrite, :done])

      probe = fn repo ->
        if rewrite.() == :rewrite, do: repo.query!("VACUUM FULL notes")
        %{db: 0, wal: 0, copy: 0}
      end

      log = capture_log(fn -> assert run(watched(fake, local_probe: probe)) == :done end)

      assert log =~ "after the swap committed"
      assert ledger() == true
    end
  end

  # SQL phase 2, C2: the same flag-gated, disk-floored run over a table
  # list, one ledger per table, so W1 can repack `note_bodies`.
  describe "the table list" do
    test "the default is notes alone, as before" do
      assert NotesRepack.name("notes") == NotesRepack.name()
      fake = fake_client!(:cleanup)

      capture_log(fn ->
        assert run(watched(fake, flag: seq([true, true, false]))) == {:error, :flag_off}
      end)

      assert File.read!(fake.mark <> ".args") =~ "--table=public.notes "
    end

    test "given note_bodies, the run repacks note_bodies under its own ledger" do
      # The notes ledger being done does not skip another table.
      unboxed(fn ->
        Engram.DataMigrations.mark_done(NotesRepack.name(), NotesRepack.version())
      end)

      fake = fake_client!({:exit_after_ms, 300})
      rewrite = seq([:rewrite, :done])
      test = self()

      probe = fn repo ->
        if rewrite.() == :rewrite do
          send(test, {:forced_during_run, force_of(repo, "note_bodies")})
          repo.query!("VACUUM FULL note_bodies")
        end

        %{db: 0, wal: 0, copy: 0}
      end

      capture_log(fn ->
        assert run(watched(fake, tables: ["note_bodies"], local_probe: probe)) == :done
      end)

      assert File.read!(fake.mark <> ".args") =~ "--table=public.note_bodies "
      assert_received {:forced_during_run, false}
      assert ledger(NotesRepack.name("note_bodies")) == true
      assert NotesRepack.name("note_bodies") != NotesRepack.name()
      assert forced?("note_bodies")
      assert forced?()
    end

    test "below the disk floor note_bodies is refused, touched nothing, FORCE restored" do
      est = 2 * @gib
      need = NotesRepack.need_bytes(est)

      capture_log(fn ->
        assert {:error, {:low_disk, _, ^need}} =
                 run(
                   @on ++
                     [
                       tables: ["note_bodies"],
                       estimate: {:ok, est},
                       free_bytes: free({:ok, need - 1})
                     ]
                 )
      end)

      assert ledger(NotesRepack.name("note_bodies")) == nil
      assert forced?("note_bodies")
      refute extension?()
    end

    test "a table off the list is refused before anything runs" do
      capture_log(fn ->
        assert run(@on ++ [tables: ["users"], free_bytes: free({:ok, 100 * @gib})]) ==
                 {:error, {:unknown_tables, ["users"]}}
      end)

      refute_received :free_read
    end

    test "the boot safety net restores FORCE on note_bodies too" do
      no_force!("note_bodies")

      capture_log(fn ->
        assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :cleaned
      end)

      assert forced?("note_bodies")
    end
  end

  defp force_of(repo, table) do
    %{rows: [[f]]} =
      repo.query!("SELECT relforcerowsecurity FROM pg_class WHERE oid = to_regclass($1)", [
        "public." <> table
      ])

    f
  end

  describe "the boot safety net (ensure_forced/2)" do
    test "FORCE off and no run: cleans up and logs an error" do
      no_force!()

      log =
        capture_log(fn ->
          assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :cleaned
        end)

      assert forced?()
      assert log =~ ~r/\[error\].*notes_repack boot check found a dead run's leftovers force_off/
    end

    test "a dead run's pg_repack session in this database with no run: terminated" do
      orphan = repack_named_session!(Repo.config()[:database])
      %{rows: [[orphan_pid]]} = Postgrex.query!(orphan, "SELECT pg_backend_pid()", [])

      log =
        capture_log(fn ->
          assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :cleaned
        end)

      # Its pool would reconnect a fresh one: stop it before the next test.
      stop(orphan)
      assert log =~ "leftovers sessions"
      refute session?(orphan_pid)
    end

    test "a pg_repack-named session in ANOTHER database is not this run's: left alone" do
      other = repack_named_session!("postgres")
      %{rows: [[other_pid]]} = Postgrex.query!(other, "SELECT pg_backend_pid()", [])

      log =
        capture_log(fn -> assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :ok end)

      assert session?(other_pid)
      stop(other)
      refute log =~ "[error]"
    end

    test "while a run holds the lock: leaves everything alone" do
      no_force!()
      hold_lock!(NotesRepack.lock_key())

      log =
        capture_log(fn -> assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :busy end)

      refute forced?()
      refute log =~ "[error]"
    end

    test "nothing left over: nothing to do" do
      log =
        capture_log(fn -> assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :ok end)

      assert forced?()
      refute log =~ "[error]"
    end

    test "the FORCE statement waits out a reader instead of failing on its first 100 ms" do
      no_force!()
      {:ok, reader} = Release.lock_session(Repo.config())
      on_exit(fn -> stop(reader) end)
      Postgrex.query!(reader, "BEGIN", [])
      Postgrex.query!(reader, "LOCK TABLE notes IN ACCESS SHARE MODE", [])
      Task.start(fn -> Process.sleep(700) && Postgrex.query!(reader, "COMMIT", []) end)

      capture_log(fn -> assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :cleaned end)
      assert forced?()
    end
  end

  describe "exclusive statements (exclusive!/2)" do
    test "take notes ACCESS EXCLUSIVE before the statement, in the same transaction" do
      {:ok, %{rows: rows}} =
        unboxed(fn ->
          NotesRepack.exclusive!(
            Repo,
            "SELECT mode FROM pg_locks WHERE locktype = 'relation' " <>
              "AND relation = 'public.notes'::regclass AND pid = pg_backend_pid() AND granted"
          )
        end)

      assert ["AccessExclusiveLock"] in rows
    end

    test "an app write open on notes commits; the statement waits for it, then runs" do
      no_force!()
      {:ok, writer} = Release.lock_session(Repo.config())
      on_exit(fn -> stop(writer) end)
      Postgrex.query!(writer, "BEGIN", [])
      Postgrex.query!(writer, "LOCK TABLE notes IN ROW EXCLUSIVE MODE", [])
      test = self()

      Task.start(fn ->
        Process.sleep(700)
        send(test, {:app_commit, Postgrex.query(writer, "COMMIT", [])})
      end)

      capture_log(fn -> assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :cleaned end)
      assert_receive {:app_commit, {:ok, _}}, 5_000
      assert forced?()
    end

    test "gives up after its attempts with an error line, leaving nothing half done" do
      {:ok, blocker} = Release.lock_session(Repo.config())
      on_exit(fn -> stop(blocker) end)
      Postgrex.query!(blocker, "BEGIN", [])
      Postgrex.query!(blocker, "LOCK TABLE notes IN ACCESS SHARE MODE", [])

      log =
        capture_log(fn ->
          assert_raise Postgrex.Error, fn ->
            unboxed(fn ->
              NotesRepack.exclusive!(Repo, "ALTER TABLE notes NO FORCE ROW LEVEL SECURITY", 2)
            end)
          end
        end)

      Postgrex.query!(blocker, "ROLLBACK", [])
      assert log =~ ~r/\[error\].*notes_repack gave up on ALTER TABLE notes after 2 attempts/
      assert forced?()
    end
  end

  describe "boot migrations (exclude_run/3, Release.migrate_and_drop/2)" do
    test "a run holding the lock with migrations pending: refuses loudly, runs nothing" do
      hold_lock!(NotesRepack.lock_key())

      log =
        capture_log(fn ->
          assert_raise RuntimeError, ~r/notes repack running/, fn ->
            Release.migrate_and_drop(Repo, fn _ -> true end)
          end
        end)

      assert log =~ ~r/\[error\].*a notes repack is running; refusing to migrate/
    end

    test "a run holding the lock with nothing pending: the work runs without the lock" do
      hold_lock!(NotesRepack.lock_key())
      assert NotesRepack.exclude_run(Repo.config(), fn -> false end, & &1) == false
    end

    test "no run: the work runs holding the lock, so a run cannot start under it" do
      assert NotesRepack.exclude_run(Repo.config(), fn -> true end, fn held ->
               assert held
               capture_log(fn -> assert run(@on) == :busy end)
               :ran
             end) == :ran
    end
  end

  # The real client, end to end (verify.yml `pg-repack`), with prod's role
  # shape: `notes` owned by a NON-superuser (like the RDS master) and FORCE
  # RLS on, so the owner-under-FORCE path, NO FORCE and
  # `--no-superuser-check` run for real. The extension is created by that
  # owner while briefly elevated, so it owns it as the RDS master does.
  # Writers run as `engram_app` with a tenant set, under RLS, across two
  # tenants, for the whole run: inserts (the fixture's real path), TOASTed
  # title rewrites and deletes. Ground truth: each write commits with its
  # row's md5 in `repack_truth`, a plain table the repack never touches.
  @tag :pg_repack
  @tag timeout: 600_000
  # No sandbox owner: its BEGIN is a transaction older than the copy, which
  # pg_repack waits out before the swap, forever (CI run 46815687237 sat in
  # that wait for 10 minutes; 46807368285 only finished because the
  # owner's 120 s ownership timeout killed it).
  @tag sandbox: false
  test "a real run as a non-superuser owner under concurrent app writes keeps every committed write" do
    # The run's info lines (progress, done, elapsed) into the failure log.
    Logger.put_module_level(NotesRepack, :info)
    on_exit(fn -> Logger.delete_module_level(NotesRepack) end)

    base = Repo.config()
    super_user = base[:username]
    {:ok, su} = Release.lock_session(base)

    on_exit(fn ->
      {:ok, su} = Release.lock_session(base)

      for sql <- [
            "DROP TABLE IF EXISTS repack_truth",
            "ALTER TABLE notes OWNER TO #{super_user}",
            "DROP OWNED BY repack_owner",
            "DROP ROLE IF EXISTS repack_owner"
          ],
          do: Postgrex.query(su, sql, [])

      GenServer.stop(su)
    end)

    for sql <- [
          "CREATE ROLE repack_owner LOGIN PASSWORD 'repack' NOSUPERUSER NOBYPASSRLS",
          "GRANT CREATE ON DATABASE #{base[:database]} TO repack_owner",
          "GRANT pg_monitor TO repack_owner",
          "GRANT SELECT, INSERT, UPDATE ON data_migrations TO repack_owner",
          "ALTER TABLE notes OWNER TO repack_owner",
          "ALTER TABLE notes FORCE ROW LEVEL SECURITY"
        ],
        do: Postgrex.query!(su, sql, [])

    # The writers' sessions carry prod's app session settings
    # (lock_timeout 10 s, idle-in-transaction 60 s), so a write blocked
    # behind the repack fails the way a prod write would.
    {:ok, super_repo} =
      Repo.start_link(
        name: nil,
        pool: DBConnection.ConnectionPool,
        pool_size: 4,
        parameters: Engram.RuntimeConfig.repo_parameters(:app)
      )

    owner_config = Keyword.merge(base, username: "repack_owner", password: "repack")

    # A `url:` (CI's DATABASE_URL) is parsed AFTER the options and wins over
    # `username:`, so the owner's login must be a url of its own, or this
    # repo silently connects as the superuser (pg-repack run 46799340974).
    owner_url =
      "ecto://repack_owner:repack@#{base[:hostname]}:#{base[:port] || 5432}/#{base[:database]}"

    {:ok, owner_repo} =
      Repo.start_link(name: nil, pool: DBConnection.ConnectionPool, pool_size: 3, url: owner_url)

    # The shape this test exists for: the run's session is the non-superuser owner.
    assert as_repo(owner_repo, fn ->
             Repo.query!(
               "SELECT current_user, (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)"
             ).rows
           end) == [["repack_owner", false]]

    owners = as_repo(super_repo, fn -> seed!() end)

    # sandbox: false commits for real: delete the two tenants (their vaults
    # cascade to every note and its child rows, the writer's included) and
    # prove nothing of theirs is left. Registered after the role cleanup, so
    # it runs first (on_exit is LIFO), while the superuser still owns all.
    user_ids = Enum.map(owners, &Ecto.UUID.dump!(&1.user.id))

    on_exit(fn ->
      {:ok, su} = Release.lock_session(base)

      try do
        Postgrex.query!(su, "DELETE FROM vaults WHERE user_id = ANY($1)", [user_ids])
        Postgrex.query!(su, "DELETE FROM users WHERE id = ANY($1)", [user_ids])

        %{rows: [[users, vaults, notes]]} =
          Postgrex.query!(
            su,
            "SELECT (SELECT count(*) FROM users WHERE id = ANY($1)), " <>
              "(SELECT count(*) FROM vaults WHERE user_id = ANY($1)), " <>
              "(SELECT count(*) FROM notes WHERE user_id = ANY($1))",
            [user_ids]
          )

        assert {users, vaults, notes} == {0, 0, 0}
      after
        GenServer.stop(su)
      end
    end)

    [node, rls, force, toast, policies] = as_repo(super_repo, &catalog/0)
    assert force

    install = fn repo ->
      Postgrex.query!(su, "ALTER ROLE repack_owner SUPERUSER", [])

      try do
        result = NotesRepack.install(repo)

        # Installed by the owner, so the owner owns the extension and its schema.
        assert Repo.query!(
                 "SELECT extowner::regrole::text, (SELECT nspowner::regrole::text FROM pg_namespace " <>
                   "WHERE nspname = 'repack') FROM pg_extension WHERE extname = 'pg_repack'"
               ).rows == [["repack_owner", "repack_owner"]]

        result
      after
        Postgrex.query!(su, "ALTER ROLE repack_owner NOSUPERUSER", [])
      end
    end

    writer = start_writer(super_repo, owners)
    started = System.monotonic_time(:millisecond)

    {result, log} =
      as_repo(owner_repo, fn ->
        with_log(fn ->
          NotesRepack.run(Repo,
            flag: &flag_true/0,
            free_bytes: fn -> {:ok, 100 * @gib} end,
            install: install,
            conn_config: owner_config,
            tick_ms: 500,
            # Abort (and clean up, asserted below) well inside the test's
            # 600 s, so a stuck run fails with its own log, not a timeout.
            max_run_ms: 240_000
          )
        end)
      end)

    finished = System.monotonic_time(:millisecond)
    send(writer, :stop)
    assert_receive {:writer_done, ops, errors}, 30_000

    # Done or aborted, the run leaves nothing behind: no extension, no
    # repack schema, FORCE back on (asserted first, so an abort still proves
    # its cleanup).
    as_repo(super_repo, fn ->
      assert Repo.query!("SELECT 1 FROM pg_extension WHERE extname = 'pg_repack'").rows == []
      assert Repo.query!("SELECT 1 FROM pg_namespace WHERE nspname = 'repack'").rows == []
      assert [[_, _, true | _]] = [catalog()]
    end)

    assert result == :done, "run log:\n" <> log
    assert errors == []
    during = Enum.filter(ops, fn {_, _, at, _} -> at >= started and at <= finished end)
    assert MapSet.new(during, &elem(&1, 0)) == MapSet.new([:insert, :update, :delete])
    assert MapSet.new(during, &elem(&1, 1)) == MapSet.new([0, 1])
    assert Enum.max(Enum.map(ops, &elem(&1, 3))) < 5_000

    as_repo(super_repo, fn ->
      %{rows: [truth]} =
        Repo.query!(
          "SELECT count(*), md5(string_agg(id::text || h, '|' ORDER BY id)) FROM repack_truth"
        )

      %{rows: [actual]} =
        Repo.query!(
          "SELECT count(*), md5(string_agg(id::text || md5(n::text), '|' ORDER BY id)) FROM notes n"
        )

      assert actual == truth

      [node2, rls2, force2, toast2, policies2] = catalog()
      assert node2 != node
      assert {rls2, force2, policies2} == {rls, force, policies}
      assert rls2 and force2
      assert toast2 < div(toast, 4)
      assert Repo.query!("SELECT 1 FROM pg_extension WHERE extname = 'pg_repack'").rows == []
    end)

    assert ledger() == true
  end

  defp as_repo(pid, fun) do
    prev = Repo.put_dynamic_repo(pid)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(prev)
    end
  end

  # Two tenants, 1,000 notes each, each row carrying ~4 KB of out-of-line
  # random bytes in a column then dropped (prod's residue), and the truth
  # table every writer can write.
  defp seed! do
    owners =
      for t <- 1..2 do
        {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
        vault = Engram.Fixtures.insert_vault!(user, "Repack #{t}")
        entries = for i <- 1..1_000, do: %{path: "s#{i}.md", content: "seed #{i}\n"}
        ids = Engram.Fixtures.insert_notes!(user, vault, entries)
        %{user: user, vault: vault, hot: Enum.take(ids, 20), doomed: Enum.drop(ids, 20)}
      end

    Repo.query!("ALTER TABLE notes ADD COLUMN repack_junk bytea")
    Repo.query!("UPDATE notes SET repack_junk = #{@random_4k}")
    Repo.query!("ALTER TABLE notes DROP COLUMN repack_junk")
    Repo.query!("CREATE TABLE repack_truth (id uuid PRIMARY KEY, h text NOT NULL)")
    Repo.query!("GRANT ALL ON repack_truth TO engram_app")
    Repo.query!("INSERT INTO repack_truth SELECT id, md5(n::text) FROM notes n")
    owners
  end

  defp catalog do
    %{rows: [row]} =
      Repo.query!("""
      SELECT c.relfilenode, c.relrowsecurity, c.relforcerowsecurity,
             pg_total_relation_size(c.reltoastrelid),
             (SELECT string_agg(polname, ',' ORDER BY polname) FROM pg_policy WHERE polrelid = c.oid)
      FROM pg_class c WHERE c.oid = 'public.notes'::regclass
      """)

    row
  end

  # Round-robin over the tenants: insert a note, rewrite a hot note's title
  # with 4 KB (TOASTed), delete a seeded note. Each op runs as engram_app
  # with its tenant set and commits with its truth row. Reports
  # `{kind, tenant, at_ms, took_ms}` per committed op, and every failure.
  defp start_writer(super_repo, owners) do
    test = self()

    spawn_link(fn ->
      Repo.put_dynamic_repo(super_repo)
      done = write_loop(%{owners: List.to_tuple(owners), i: 0, ops: [], errors: []})
      send(test, {:writer_done, done.ops, done.errors})
    end)
  end

  defp write_loop(state) do
    receive do
      :stop -> state
    after
      0 ->
        t = rem(state.i, 2)
        kind = Enum.at([:insert, :update, :delete], rem(div(state.i, 2), 3))
        owner = elem(state.owners, t)
        t0 = System.monotonic_time(:millisecond)

        result =
          try do
            Repo.with_tenant(owner.user.id, fn ->
              Repo.query!("SET LOCAL ROLE engram_app")

              # The first writes prove the shape: the app role, a tenant set.
              if state.i < 2 do
                [[role, tenant]] =
                  Repo.query!("SELECT current_user, current_setting('app.current_tenant', true)").rows

                if {role, tenant} != {"engram_app", owner.user.id},
                  do: raise("writer runs as #{role} tenant #{inspect(tenant)}")
              end

              write(kind, owner, state.i)
            end)
          rescue
            e -> {:error, Exception.message(e)}
          end

        t1 = System.monotonic_time(:millisecond)

        state =
          case result do
            {:ok, owner} ->
              %{
                state
                | owners: put_elem(state.owners, t, owner),
                  ops: [{kind, t, t1, t1 - t0} | state.ops]
              }

            error ->
              %{state | errors: [{kind, error} | state.errors]}
          end

        # ~200 writes a second across both tenants: well above prod's notes
        # write rate, and still a pace the log replay can catch up with
        # (an unpaced writer can keep the log above switch_threshold).
        Process.sleep(5)
        write_loop(%{state | i: state.i + 1})
    end
  end

  defp write(:insert, owner, i) do
    note =
      Engram.Fixtures.insert_note!(owner.user, owner.vault, %{
        path: "w#{i}.md",
        content: "w #{i}\n"
      })

    truth!(note.id)
    # Every insert becomes a later delete's target, so deletes never run
    # out however long the run takes (CI run 46807368285 ran the seeded
    # 980 per tenant dry: `no function clause matching in write/3`).
    %{owner | doomed: owner.doomed ++ [note.id]}
  end

  defp write(:update, owner, i) do
    id = Enum.at(owner.hot, rem(i, length(owner.hot)))
    Repo.query!("UPDATE notes SET title_ciphertext = #{@random_4k} WHERE id = $1", [uuid(id)])
    truth!(id)
    owner
  end

  defp write(:delete, %{doomed: [id | rest]} = owner, _i) do
    Repo.query!("DELETE FROM notes WHERE id = $1", [uuid(id)])
    Repo.query!("DELETE FROM repack_truth WHERE id = $1", [uuid(id)])
    %{owner | doomed: rest}
  end

  defp truth!(id) do
    Repo.query!(
      "INSERT INTO repack_truth SELECT id, md5(n::text) FROM notes n WHERE id = $1 " <>
        "ON CONFLICT (id) DO UPDATE SET h = EXCLUDED.h",
      [uuid(id)]
    )
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)
end
