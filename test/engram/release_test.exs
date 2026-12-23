defmodule Engram.ReleaseTest do
  @moduledoc """
  Guards the self-disable safety property of `Engram.Release.reset_baseline/0`,
  the one-shot used to heal the PG18/uuidv7 cutover on a DB that was upgraded
  in-place instead of wiped (see
  `docs/context/pg18-uuidv7-prod-crashloop-2026-06-11.md`).

  The destructive `DROP SCHEMA` path is verified out-of-band against a real
  PG18 with a legacy integer-PK dump — it cannot run inside the sandbox. What
  MUST be locked here is the guard that makes the reset a no-op on a healthy
  uuid schema, so the env flag can never wipe live data.
  """
  use Engram.DataCase, async: false

  import Engram.RlsCase, only: [as_prod_role: 1, as_prod_role_committing: 1]

  alias Engram.Release
  alias Engram.Repo

  # A repo whose ALTER ROLE fails the way Postgres does when the master
  # holds no ADMIN OPTION on a hand-made role (PG16+), with the statement
  # (and so the verifier) carried in the error, as Postgrex does.
  defmodule AlterFailsRepo do
    def query!(sql, params, opts \\ [])

    def query!("SELECT EXISTS" <> _, [_role], _opts), do: %{rows: [[true]]}

    def query!("ALTER ROLE" <> _ = sql, [], opts) do
      send(self(), {:alter_role, sql, opts})

      # The struct as Postgrex returns it from a query (exception/1 would
      # drop :query, the field that carries the verifier into the message).
      raise %Postgrex.Error{
        query: sql,
        postgres: %{
          code: :insufficient_privilege,
          pg_code: "42501",
          severity: "ERROR",
          message: "permission denied to alter role"
        }
      }
    end
  end

  describe "legacy_integer_pk?/2" do
    test "returns false for the current uuid `terms_versions` schema" do
      refute Release.legacy_integer_pk?(Repo, "terms_versions")
    end

    test "returns true for an integer-PK table (the broken legacy state)" do
      Repo.query!("CREATE TABLE reset_probe_legacy (id bigint NOT NULL)", [])
      assert Release.legacy_integer_pk?(Repo, "reset_probe_legacy")
    end

    test "returns false when the table is absent (fresh DB — let migrate handle it)" do
      refute Release.legacy_integer_pk?(Repo, "table_that_does_not_exist")
    end
  end

  describe "verify_schema_baseline!/2" do
    test "returns :ok for the current uuid `terms_versions` schema" do
      assert :ok == Release.verify_schema_baseline!(Repo, "terms_versions")
    end

    test "returns :ok when the sentinel table is absent (fresh DB)" do
      assert :ok == Release.verify_schema_baseline!(Repo, "table_that_does_not_exist")
    end

    test "raises an actionable error on a legacy integer-PK table" do
      Repo.query!("CREATE TABLE baseline_probe_legacy (id bigint NOT NULL)", [])

      err =
        assert_raise RuntimeError, fn ->
          Release.verify_schema_baseline!(Repo, "baseline_probe_legacy")
        end

      # Names the offending column and the documented remedy so the operator
      # gets a one-line diagnosis instead of a cryptic Ecto.UUID crash-loop.
      assert err.message =~ "baseline_probe_legacy.id"
      assert err.message =~ "ENGRAM_DB_RESET_BASELINE"
    end
  end

  describe "verify_schema_baseline/0" do
    test "returns :ok on a healthy uuid schema (all configured repos)" do
      assert :ok == Release.verify_schema_baseline()
    end
  end

  # Both run in their own `eval` while a sibling task may be migrating. With
  # the app Repo's 10s lock_timeout a boot behind that migration fails instead
  # of waiting, so they open the migrator's session like migrate/0.
  describe "migrator session" do
    setup do
      original = Application.get_env(:engram, Repo)
      on_exit(fn -> Application.put_env(:engram, Repo, original) end)

      Application.put_env(
        :engram,
        Repo,
        Keyword.put(original, :parameters, Engram.RuntimeConfig.repo_parameters(:app))
      )
    end

    test "verify_schema_baseline/0 swaps the app Repo's session parameters for UTC only" do
      assert :ok == Release.verify_schema_baseline()
      assert Application.get_env(:engram, Repo)[:parameters] == [timezone: "UTC"]
    end

    test "prepare_database/0 swaps the app Repo's session parameters for UTC only" do
      assert :ok == Release.prepare_database()
      assert Application.get_env(:engram, Repo)[:parameters] == [timezone: "UTC"]
    end
  end

  # A lock session that lost its backend (network drop, RDS failover,
  # pg_terminate_backend) has lost its advisory lock. It must not reconnect
  # silently and let the holder run on unguarded (a second reconcile walk or
  # migrator would start beside it): the holder dies with it.
  describe "with_lock_session/2" do
    test "a holder whose session backend dies is killed, never left running unlocked" do
      parent = self()

      {holder, ref} =
        spawn_monitor(fn ->
          Release.with_lock_session(Repo.config(), fn conn ->
            %{rows: [[pid]]} = Postgrex.query!(conn, "SELECT pg_backend_pid()", [])
            send(parent, {:backend, pid})
            receive do: (:never -> :ok)
          end)
        end)

      assert_receive {:backend, backend}, 5_000

      Release.with_lock_session(Repo.config(), fn conn ->
        Postgrex.query!(conn, "SELECT pg_terminate_backend($1)", [backend])
      end)

      assert_receive {:DOWN, ^ref, :process, ^holder, _reason}, 5_000
    end

    test "returns the function's result and closes the session after a raise" do
      key = 2_128_000_099
      lock = &Postgrex.query!(&1, "SELECT pg_try_advisory_lock($1)", [key]).rows

      # The server ends a closed session's backend asynchronously, so a
      # fresh session may briefly still see the old holder: poll.
      taken? = fn ->
        Enum.any?(1..50, fn _ ->
          Release.with_lock_session(Repo.config(), fn conn -> lock.(conn) end) == [[true]] or
            (Process.sleep(100) && false)
        end)
      end

      assert taken?.()

      assert_raise RuntimeError, fn ->
        Release.with_lock_session(Repo.config(), fn conn ->
          Enum.find(1..50, fn _ -> lock.(conn) == [[true]] or (Process.sleep(100) && false) end) ||
            flunk("lock never free")

          raise "boom"
        end)
      end

      # The raised holder's session is closed, so its lock is free again.
      assert taken?.()
    end
  end

  # #2128: web and worker boot migrators ran one CONCURRENTLY migration at
  # the same time and deadlocked. The lock must make a second migrator wait.
  describe "with_migration_lock/3" do
    test "a second caller waits until the first one finishes" do
      parent = self()

      first =
        Task.async(fn ->
          Release.with_migration_lock(Repo.config(), fn ->
            send(parent, :first_in)
            receive do: (:release -> :first_done)
          end)
        end)

      assert_receive :first_in, 5_000

      second =
        Task.async(fn ->
          Release.with_migration_lock(Repo.config(), fn -> send(parent, :second_in) end, 50)
        end)

      refute_receive :second_in, 300
      send(first.pid, :release)
      assert Task.await(first) == :first_done
      assert_receive :second_in, 5_000
      Task.await(second)
    end

    test "releases the lock when the function raises" do
      assert_raise RuntimeError, fn ->
        Release.with_migration_lock(Repo.config(), fn -> raise "boom" end)
      end

      assert Release.with_migration_lock(Repo.config(), fn -> :ok end, 50) == :ok
    end

    # prepare_database runs on every task too: two concurrent GRANT ON ALL
    # TABLES rewrite the same pg_class rows and one fails with "tuple
    # concurrently updated". reset_baseline drops the schema and replays
    # migrations, so a second one must re-check under the lock.
    for eval <- [:prepare_database, :reset_baseline] do
      test "#{eval}/0 waits for the migration lock" do
        eval = unquote(eval)
        original = Application.get_env(:engram, Repo)
        on_exit(fn -> Application.put_env(:engram, Repo, original) end)
        parent = self()

        holder =
          Task.async(fn ->
            Release.with_migration_lock(Repo.config(), fn ->
              send(parent, :held)
              receive do: (:release -> :ok)
            end)
          end)

        assert_receive :held, 5_000

        waiter =
          Task.async(fn -> send(parent, {:done, Function.capture(Release, eval, 0).()}) end)

        refute_receive {:done, _}, 500
        send(holder.pid, :release)
        Task.await(holder)
        assert_receive {:done, :ok}, 5_000
        Task.await(waiter)
      end
    end
  end

  describe "reset_baseline/0" do
    # It replays every migration when it fires, so it must open the migrator's
    # session like migrate/0 does: the app Repo's lock_timeout would fail a
    # CREATE INDEX CONCURRENTLY and leave an INVALID index behind.
    test "swaps the app Repo's session parameters for UTC only before it runs, like migrate/0" do
      original = Application.get_env(:engram, Repo)
      on_exit(fn -> Application.put_env(:engram, Repo, original) end)

      Application.put_env(
        :engram,
        Repo,
        Keyword.put(original, :parameters, Engram.RuntimeConfig.repo_parameters(:app))
      )

      # A healthy uuid schema: the reset itself is a no-op.
      assert :ok == Release.reset_baseline()

      assert Application.get_env(:engram, Repo)[:parameters] == [timezone: "UTC"]
    end
  end

  describe "set_engram_app_password/1" do
    # Reaches Postgres directly rather than through prepare_database/0, which
    # opens its own connection via Ecto.Migrator.with_repo and escapes the
    # sandbox.

    setup do
      Repo.query!(
        "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_app') " <>
          "THEN CREATE ROLE engram_app NOINHERIT LOGIN; END IF; END $$;"
      )

      on_exit(fn -> System.delete_env("ENGRAM_APP_DB_PASSWORD") end)
      :ok
    end

    defp verifier do
      %{rows: [[v]]} =
        Repo.query!("SELECT rolpassword FROM pg_authid WHERE rolname = 'engram_app'")

      v
    end

    test "unset is a no-op" do
      System.delete_env("ENGRAM_APP_DB_PASSWORD")
      before = verifier()

      assert :ok = Release.set_engram_app_password(Repo)
      assert verifier() == before
    end

    test "EMPTY is a no-op, not `PASSWORD ''`" do
      # The dangerous case. An empty ECS/SOPS value reaching Postgres verbatim
      # would set a password anyone can authenticate as, and it would look like
      # a successful rotation. Same "" handling as MAINTENANCE_DATABASE_URL in
      # runtime.exs, for the same reason.
      System.put_env("ENGRAM_APP_DB_PASSWORD", "")
      before = verifier()

      assert :ok = Release.set_engram_app_password(Repo)
      assert verifier() == before
    end

    test "the verifier matches the one Postgres builds for the same password" do
      # The load-bearing test, and it took two attempts to make it real.
      #
      # A hand-rolled SCRAM verifier that is subtly wrong — wrong iteration
      # count, HMAC and SHA transposed, salt encoded before it is used — still
      # WRITES fine and still reads back as a plausible `SCRAM-SHA-256$...`
      # string. So the obvious test is "can the role log in afterwards".
      #
      # That test was VACUOUS here: this dev/CI cluster authenticates local
      # connections with `trust`, so a deliberately wrong password connected
      # happily. The negative control is the only reason that was caught, and
      # it is why this asserts against a reference instead.
      #
      # The reference is Postgres itself. Let it build a verifier from the
      # plaintext, take ITS salt and iteration count, rebuild with our function,
      # and require the StoredKey and ServerKey to match byte for byte. That
      # cannot pass against wrong crypto, and it needs no pinned vector that
      # could drift.
      password = "pw-#{System.unique_integer([:positive])}-Aa1!"

      Repo.query!("ALTER ROLE engram_app PASSWORD '#{password}'")
      theirs = verifier()

      assert ["SCRAM-SHA-256", rest] = String.split(theirs, "$", parts: 2)
      assert [params, keys] = String.split(rest, "$", parts: 2)
      assert [iterations, salt_b64] = String.split(params, ":", parts: 2)
      assert {:ok, salt} = Base.decode64(salt_b64)

      assert iterations == "4096",
             "Postgres default changed; @scram_iterations must follow it"

      ours = Release.scram_verifier(password, salt)

      assert String.ends_with?(ours, keys),
             "our StoredKey:ServerKey differ from Postgres' for the same password + salt"

      assert ours == theirs
    end

    test "the plaintext never appears in the statement sent to Postgres" do
      # `ALTER ROLE` takes no bind parameter, so the value becomes statement
      # TEXT — and pg_stat_statements does not normalise utility statements.
      # `engram_metrics_ro` holds pg_monitor and can read that view, so a
      # plaintext password here would be readable by the metrics exporter.
      password = "unmistakable-plaintext-marker"
      System.put_env("ENGRAM_APP_DB_PASSWORD", password)

      assert :ok = Release.set_engram_app_password(Repo)

      stored = verifier()
      assert stored =~ "SCRAM-SHA-256$4096:"
      refute stored =~ password
    end

    test "a password containing a quote cannot break out" do
      # Every byte of the verifier is base64 or punctuation generated by the
      # release module, never by the password, so there is no input that closes
      # the quote. Asserted rather than reasoned about.
      System.put_env("ENGRAM_APP_DB_PASSWORD", "a'; DROP TABLE notes; --")

      assert :ok = Release.set_engram_app_password(Repo)

      assert %{rows: [[true]]} =
               Repo.query!("SELECT to_regclass('public.notes') IS NOT NULL")
    end

    test "re-applying is idempotent, so running it on every boot is safe" do
      # It runs on EVERY boot by design: setting the password only inside the
      # IF NOT EXISTS branch would mean a rotated secret never reaches Postgres
      # and the app locks itself out at the next task replacement. The salt is
      # fresh each time, so the verifier differs while the password does not.
      System.put_env("ENGRAM_APP_DB_PASSWORD", "stable-value")

      assert :ok = Release.set_engram_app_password(Repo)
      first = verifier()
      assert :ok = Release.set_engram_app_password(Repo)

      assert verifier() != first, "expected a fresh salt on each application"
    end
  end

  describe "set_engram_maintenance_password/1" do
    # Same mechanism as set_engram_app_password/1 (one shared implementation),
    # so this pins only what differs: the env var and the role it lands on, and
    # that it never touches engram_app's credential.

    setup do
      Repo.query!(
        "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_maintenance') " <>
          "THEN CREATE ROLE engram_maintenance NOINHERIT LOGIN; END IF; END $$;"
      )

      on_exit(fn -> System.delete_env("ENGRAM_MAINTENANCE_DB_PASSWORD") end)
      :ok
    end

    defp verifier_for(role) do
      %{rows: [[v]]} = Repo.query!("SELECT rolpassword FROM pg_authid WHERE rolname = $1", [role])
      v
    end

    test "unset and EMPTY are no-ops" do
      before = verifier_for("engram_maintenance")

      System.delete_env("ENGRAM_MAINTENANCE_DB_PASSWORD")
      assert :ok = Release.set_engram_maintenance_password(Repo)

      System.put_env("ENGRAM_MAINTENANCE_DB_PASSWORD", "")
      assert :ok = Release.set_engram_maintenance_password(Repo)

      assert verifier_for("engram_maintenance") == before
    end

    test "applies a SCRAM verifier to engram_maintenance, never the plaintext, and leaves engram_app alone" do
      app_before = verifier_for("engram_app")
      password = "maintenance-plaintext-marker"
      System.put_env("ENGRAM_MAINTENANCE_DB_PASSWORD", password)

      assert :ok = Release.set_engram_maintenance_password(Repo)

      stored = verifier_for("engram_maintenance")
      assert stored =~ "SCRAM-SHA-256$4096:"
      refute stored =~ password
      assert verifier_for("engram_app") == app_before
    end
  end

  describe "set_engram_metrics_ro_password/1" do
    # engram_metrics_ro (the Alloy pg_stat_statements scrape role) is created
    # by hand through the bastion in prod only. Staging and self-host have no
    # such role and no ENGRAM_METRICS_DB_PASSWORD, so both "unset" and "role
    # absent" must be silent no-ops rather than a boot crash.

    setup do
      on_exit(fn -> System.delete_env("ENGRAM_METRICS_DB_PASSWORD") end)
      :ok
    end

    defp create_metrics_ro do
      Repo.query!(
        "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_metrics_ro') " <>
          "THEN CREATE ROLE engram_metrics_ro LOGIN; END IF; END $$;"
      )
    end

    defp metrics_verifier do
      %{rows: [[v]]} =
        Repo.query!("SELECT rolpassword FROM pg_authid WHERE rolname = 'engram_metrics_ro'")

      v
    end

    # The password a stored verifier encodes, checked by rebuilding the
    # verifier with its own salt: equal means the same password still logs in.
    defp encodes?(stored, password) do
      ["SCRAM-SHA-256", _iterations, salt_b64 | _] = String.split(stored, ["$", ":"])
      Release.scram_verifier(password, Base.decode64!(salt_b64)) == stored
    end

    test "unset and EMPTY are no-ops" do
      create_metrics_ro()
      before = metrics_verifier()

      System.delete_env("ENGRAM_METRICS_DB_PASSWORD")
      assert :ok = Release.set_engram_metrics_ro_password(Repo)

      System.put_env("ENGRAM_METRICS_DB_PASSWORD", "")
      assert :ok = Release.set_engram_metrics_ro_password(Repo)

      assert metrics_verifier() == before
    end

    test "unset does not even need the role to exist (staging, self-host)" do
      Repo.query!("DROP ROLE IF EXISTS engram_metrics_ro")
      System.delete_env("ENGRAM_METRICS_DB_PASSWORD")

      assert :ok = Release.set_engram_metrics_ro_password(Repo)
    end

    test "set but role absent skips instead of crashing the boot, and creates nothing" do
      Repo.query!("DROP ROLE IF EXISTS engram_metrics_ro")
      System.put_env("ENGRAM_METRICS_DB_PASSWORD", "metrics-plaintext-marker")

      assert :ok = Release.set_engram_metrics_ro_password(Repo)

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*)::int FROM pg_roles WHERE rolname = 'engram_metrics_ro'"
               )
    end

    test "applies a SCRAM verifier to engram_metrics_ro, never the plaintext, and leaves the other roles alone" do
      create_metrics_ro()

      Repo.query!(
        "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_app') " <>
          "THEN CREATE ROLE engram_app NOINHERIT LOGIN; END IF; END $$;"
      )

      %{rows: [[app_before]]} =
        Repo.query!("SELECT rolpassword FROM pg_authid WHERE rolname = 'engram_app'")

      password = "metrics-plaintext-marker"
      System.put_env("ENGRAM_METRICS_DB_PASSWORD", password)

      assert :ok = Release.set_engram_metrics_ro_password(Repo)

      stored = metrics_verifier()
      assert stored =~ "SCRAM-SHA-256$4096:"
      refute stored =~ password
      assert encodes?(stored, password)

      assert %{rows: [[^app_before]]} =
               Repo.query!("SELECT rolpassword FROM pg_authid WHERE rolname = 'engram_app'")
    end

    test "an ALTER failure on the optional role warns and never fails boot or logs the verifier" do
      System.put_env("ENGRAM_METRICS_DB_PASSWORD", "metrics-plaintext-marker")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Release.set_engram_metrics_ro_password(AlterFailsRepo)
        end)

      assert log =~ "engram_metrics_ro"
      assert log =~ "42501"
      # Rendered by the shared Postgrex.Error redactor (severity, SQLSTATE,
      # name), the same shape every other boot and job error logs.
      assert log =~
               Engram.Logger.Metadata.safe_reason(%Postgrex.Error{
                 postgres: %{severity: "ERROR", pg_code: "42501", code: :insufficient_privilege}
               })

      refute log =~ "SCRAM-SHA-256"
      refute log =~ "metrics-plaintext-marker"
    end

    test "an unchanged password stays valid across boots; a new one replaces it" do
      create_metrics_ro()
      System.put_env("ENGRAM_METRICS_DB_PASSWORD", "stable-value")
      assert :ok = Release.set_engram_metrics_ro_password(Repo)
      assert :ok = Release.set_engram_metrics_ro_password(Repo)
      assert encodes?(metrics_verifier(), "stable-value")

      System.put_env("ENGRAM_METRICS_DB_PASSWORD", "rotated-value")
      assert :ok = Release.set_engram_metrics_ro_password(Repo)
      assert encodes?(metrics_verifier(), "rotated-value")
      refute encodes?(metrics_verifier(), "stable-value")
    end
  end

  describe "a password that cannot be applied to a role the app needs" do
    @secret "boot-plaintext-marker"

    for {setter, role, env_var} <- [
          {:set_engram_app_password, "engram_app", "ENGRAM_APP_DB_PASSWORD"},
          {:set_engram_maintenance_password, "engram_maintenance",
           "ENGRAM_MAINTENANCE_DB_PASSWORD"}
        ] do
      test "#{role}: still fails boot, naming only the role and error code" do
        System.put_env(unquote(env_var), @secret)
        on_exit(fn -> System.delete_env(unquote(env_var)) end)
        metadata = Logger.metadata()

        {error, stacktrace} =
          try do
            apply(Release, unquote(setter), [AlterFailsRepo])
            flunk("boot did not fail")
          rescue
            e in RuntimeError -> {e, __STACKTRACE__}
          end

        assert error.message =~ unquote(role)
        assert error.message =~ "42501"

        # Everything a crash report renders: the struct, its formatted form,
        # the frames (with any argument lists) and the process metadata.
        report =
          Exception.format(:error, error, stacktrace) <>
            inspect({error, stacktrace, Logger.metadata()}, limit: :infinity)

        for leak <- ["SCRAM-SHA-256", "ALTER ROLE", @secret] do
          refute report =~ leak
        end

        assert Logger.metadata() == metadata

        # Ecto must not log the statement either.
        assert_received {:alter_role, _sql, opts}
        assert opts[:log] == false
      end
    end
  end

  describe "do_prepare_database/1 boot DDL" do
    # rollback-compat (ci/rollback-compat/ddl-log.sh) logs NEW's boot DDL with
    # event triggers and subtracts what every boot logs, read from NEW's own
    # ci/rollback-compat/boot-ddl.txt. A GRANT added to prepare_database
    # without a line there fails every live pair at release time; this fails
    # the PR instead. The triggers live in the sandbox transaction and roll
    # back with it; other sessions never see them.
    test "logs exactly the baseline in ci/rollback-compat/boot-ddl.txt" do
      Repo.query!("CREATE TEMP TABLE boot_ddl_log (tag text, obj text)")

      Repo.query!("""
      CREATE FUNCTION public.release_test_boot_ddl() RETURNS event_trigger LANGUAGE plpgsql AS $$
      DECLARE r record;
      BEGIN
        FOR r IN SELECT * FROM pg_event_trigger_ddl_commands() LOOP
          INSERT INTO boot_ddl_log VALUES (r.command_tag, r.object_identity);
        END LOOP;
      END $$
      """)

      Repo.query!(
        "CREATE EVENT TRIGGER boot_ddl ON ddl_command_end EXECUTE FUNCTION public.release_test_boot_ddl()"
      )

      assert :ok = Release.do_prepare_database(Repo)
      Repo.query!("DROP EVENT TRIGGER boot_ddl")

      got =
        Repo.query!("SELECT tag || ' ' || coalesce(obj, '-') FROM boot_ddl_log").rows
        |> List.flatten()
        |> Enum.sort()

      want =
        "ci/rollback-compat/boot-ddl.txt"
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.starts_with?(&1, "#"))
        |> Enum.sort()

      assert got == want
    end
  end

  # Prod's `public` was recreated by the PG18 wipe with `GRANT ALL ... TO
  # engram_app`, so the app role could create objects there (#3097). A fresh
  # test database grants it no CREATE: rebuild prod's ACL first.
  describe "do_prepare_database/1 app role CREATE on public (#3097)" do
    defmodule FailingCheckRepo do
      def query!(sql, params), do: Engram.Repo.query!(sql, params)

      def query("DO " <> _ = sql, params), do: Engram.Repo.query(sql, params)
      def query(_check, _params), do: {:error, %RuntimeError{message: "check blew up"}}
    end

    setup do
      Repo.query!("GRANT ALL ON SCHEMA public TO engram_app")
      Repo.query!("GRANT CREATE ON SCHEMA public TO PUBLIC")
      :ok
    end

    defp create_as_app(table),
      do: as_prod_role(fn -> Repo.query!("CREATE TABLE public.#{table} (id int)") end)

    defp schema_create?(role),
      do:
        Repo.query!("SELECT has_schema_privilege($1, 'public', 'CREATE')", [role]).rows ==
          [[true]]

    defp grant_database_create(role) do
      [[database]] = Repo.query!("SELECT quote_ident(current_database())").rows
      Repo.query!("GRANT CREATE ON DATABASE #{database} TO #{role}")
    end

    defp database_create?(role),
      do:
        Repo.query!("SELECT has_database_privilege($1, current_database(), 'CREATE')", [role]).rows ==
          [[true]]

    defp boot_log do
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Release.do_prepare_database(Repo)
      end)
    end

    test "revokes CREATE on the database from engram_app" do
      grant_database_create("engram_app")

      log = boot_log()

      refute database_create?("engram_app")
      refute log =~ "can still create objects"
    end

    test "logs database CREATE the app role holds only through SET ROLE" do
      Repo.query!("CREATE ROLE release_test_database_creator")
      grant_database_create("release_test_database_creator")

      Repo.query!(
        "GRANT release_test_database_creator TO engram_app WITH INHERIT FALSE, SET TRUE"
      )

      assert boot_log() =~ "engram_app can still create objects (database CREATE)"
    end

    test "logs schema ownership, which a revoke does not remove" do
      Repo.query!("ALTER SCHEMA public OWNER TO engram_app")

      assert boot_log() =~ "engram_app can still create objects (schema ownership)"
    end

    # A REVOKE without CASCADE errors while engram_app has granted the right on.
    test "a failed revoke does not stop boot, and reports what is left" do
      Repo.query!("CREATE ROLE release_test_dependent")
      Repo.query!("GRANT CREATE ON SCHEMA public TO engram_app WITH GRANT OPTION")

      Repo.transaction(fn ->
        Repo.query!("SET LOCAL ROLE engram_app")
        Repo.query!("GRANT CREATE ON SCHEMA public TO release_test_dependent")
        Repo.query!("RESET ROLE")
      end)

      grant_database_create("engram_app")

      log = boot_log()

      assert log =~ "could not revoke a create right from engram_app"
      assert log =~ "engram_app can still create objects (schema CREATE)"
      # The other revoke still went through.
      refute database_create?("engram_app")
    end

    test "a failed check warns and does not stop boot" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Release.revoke_app_schema_create(FailingCheckRepo)
        end)

      assert log =~ "could not check engram_app's create rights: check blew up"
    end

    test "revokes it from engram_app and PUBLIC, idempotently" do
      assert {:returned, _} = create_as_app("planted_before")

      assert :ok = Release.do_prepare_database(Repo)
      assert :ok = Release.do_prepare_database(Repo)

      assert {:raised, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               create_as_app("planted_after")

      refute schema_create?("public")
      assert schema_create?("engram_analytics_owner")

      assert [[true]] =
               Repo.query!("SELECT has_schema_privilege('engram_app', 'public', 'USAGE')").rows
    end

    test "the app role keeps temp tables" do
      assert :ok = Release.do_prepare_database(Repo)

      assert {:returned, _} =
               as_prod_role(fn -> Repo.query!("CREATE TEMP TABLE scratch_3097 (id int)") end)
    end

    # Postgres only warns when the connecting role may not revoke, so boot has
    # to look at the outcome and say so.
    test "logs an error when the connecting role cannot revoke" do
      Repo.query!("CREATE ROLE release_test_no_grant_option")
      Repo.query!("GRANT USAGE ON SCHEMA public TO release_test_no_grant_option")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Repo.transaction(fn ->
            Repo.query!("SET LOCAL ROLE release_test_no_grant_option")
            assert :ok = Release.revoke_app_schema_create(Repo)
            Repo.query!("RESET ROLE")
          end)
        end)

      assert schema_create?("engram_app")
      assert log =~ "engram_app can still create objects (schema CREATE)"
    end

    test "logs an error when the app role may SET a role that has CREATE" do
      Repo.query!("GRANT engram_analytics_owner TO engram_app WITH INHERIT FALSE, SET TRUE")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Release.do_prepare_database(Repo)
        end)

      refute schema_create?("engram_app")
      assert log =~ "engram_app can still create objects (schema CREATE)"
    end

    test "logs nothing once the right is gone" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Release.do_prepare_database(Repo)
        end)

      refute log =~ "can still create objects"
    end

    # A single-login self-host may name its owner `engram_app`: revoking there
    # would break its own migrations.
    test "leaves CREATE alone when engram_app is the role running the step" do
      Repo.query!("ALTER SCHEMA public OWNER TO engram_app")

      assert :ok = as_prod_role_committing(fn -> Release.revoke_app_schema_create(Repo) end)

      assert schema_create?("engram_app")
    end
  end

  describe "prepare_kwsearch_feed/1" do
    # Inside the sandbox transaction: CREATE ROLE and CREATE POLICY roll back
    # with the test, so nothing leaks into the shared cluster.
    setup do
      Repo.query!("DROP ROLE IF EXISTS kwsearch_feed")
      on_exit(fn -> System.delete_env("KWSEARCH_FEED_DB_PASSWORD") end)
      :ok
    end

    defp kwsearch_role?,
      do:
        Repo.query!("SELECT count(*) FROM pg_roles WHERE rolname = 'kwsearch_feed'").rows == [[1]]

    test "self-host / default config creates no kwsearch_feed role (F16)" do
      assert :skipped = Release.prepare_kwsearch_feed(Repo)
      refute kwsearch_role?()
    end

    test "configured: the role reads keyword_feed only, through a SCRAM password (F13)" do
      Engram.ServiceConfig.put_override(:keyword_feed, true)
      System.put_env("KWSEARCH_FEED_DB_PASSWORD", "kwsearch-plaintext-marker")

      assert :ok = Release.prepare_kwsearch_feed(Repo)
      assert kwsearch_role?()

      %{rows: [[stored]]} =
        Repo.query!("SELECT rolpassword FROM pg_authid WHERE rolname = 'kwsearch_feed'")

      assert stored =~ "SCRAM-SHA-256$4096:"
      refute stored =~ "kwsearch-plaintext-marker"

      # Idempotent, and never a drop (review #4): every boot re-runs it, and
      # the policy keeps its oid, so it was never dropped and re-created.
      oids = fn ->
        Repo.query!(
          "SELECT p.oid FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid " <>
            "WHERE p.polname = 'kwsearch_feed_read' ORDER BY c.relname"
        ).rows
      end

      before = oids.()
      assert length(before) == 2
      assert :ok = Release.prepare_kwsearch_feed(Repo)
      assert :ok = Release.prepare_kwsearch_feed(Repo)
      assert oids.() == before

      user = insert(:user)

      Repo.query!("INSERT INTO keyword_feed (user_id, op) VALUES ($1, 5)", [
        Ecto.UUID.dump!(to_string(user.id))
      ])

      Repo.query!("INSERT INTO keyword_deletions (user_id, op) VALUES ($1, 5)", [
        Ecto.UUID.dump!(to_string(user.id))
      ])

      as_feed = fn sql ->
        Repo.transaction(fn ->
          Repo.query!("SET LOCAL SESSION AUTHORIZATION kwsearch_feed")
          Repo.rollback(Repo.query(sql))
        end)
        |> then(fn {:error, r} -> r end)
      end

      # Every tenant's feed rows, no tenant set.
      assert {:ok, %{rows: [[1]]}} = as_feed.("SELECT count(*) FROM keyword_feed")
      # A row exists, so 1 proves the policy (a missing one also reads 0).
      assert {:ok, %{rows: [[1]]}} = as_feed.("SELECT count(*) FROM keyword_deletions")
      assert {:ok, %{rows: [[1]]}} = as_feed.("SELECT count(*) FROM keyword_feed_horizon")
      # Nothing else, and no writes.
      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               as_feed.("SELECT count(*) FROM notes")

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               as_feed.("INSERT INTO keyword_feed (user_id, op) VALUES (gen_random_uuid(), 5)")
    end
  end
end
