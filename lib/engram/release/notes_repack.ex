defmodule Engram.Release.NotesRepack do
  @moduledoc """
  One online rewrite of `notes` with `pg_repack`, to give back the TOAST
  bytes of its dropped columns (docs/context/dropped-column-toast-residue.md).

  Not a boot step and not an Oban job: it needs the table owner (the
  migrator login), which only the entrypoint's evals hold (`entrypoint.sh`
  unsets it before the BEAM starts), and it runs for minutes. So
  `entrypoint.sh notes-repack` runs `oneoff/1` as its own eval
  (`Engram.Release.OwnerOneoff`) in a one-off ECS task, launched by engram-infra's `prod-notes-repack.yml` when a
  reviewed flags PR changes `notes_repack`. Self-host never runs it.

  A run takes a table list (`:tables`, `NOTES_REPACK_TABLES` in `oneoff/1`,
  default `["notes"]`; only `tables/0` may appear, so W1 of SQL phase 2
  can repack `note_bodies`). Each table runs steps 3 to 9 below in turn,
  under its own ledger (`name/1`) and its own disk check, with a cleanup
  after it; the first table that does not end done or skipped ends the run.
  "`notes`" below means the table being repacked.

  A run, in order (`run/2`):

    1. the run's session advisory lock (`lock_key/0`), held to the very end:
       a second run, a boot's migrations (`exclude_run/3`) and the boot
       safety net (`ensure_forced/2`) all try it and stand aside;
    2. cleanup, whatever the flag says (`cleanup/2`): terminate leftover
       `pg_repack` sessions, `DROP EXTENSION IF EXISTS pg_repack CASCADE`
       (the documented removal of a killed run's trigger, log table and
       half-built copy), FORCE ROW LEVEL SECURITY back on `notes`; each
       exclusive statement retried under a rising 100 ms..1 s lock timeout;
    3. the ledger (`notes_repack` v1): done means stop;
    4. the flag `notes_repack` (flags-only, default OFF): anything but `true`
       stops (`:disabled`); an unreadable source is an error;
    5. `NO FORCE ROW LEVEL SECURITY`: the owner is subject to FORCE RLS and
       would copy zero rows. The session and the client run with
       `row_security = off`, so a policy that still applied raises instead
       of silently filtering the copy;
    6. the disk check: free storage >= `need_bytes/1` = `peak_bytes/1` (the
       copy, measured at run time as an upper bound, plus all the WAL writing
       it generates, retained) + `abort_free_bytes/0` (the in-run abort line)
       + `margin_bytes/0`. Free storage is the MINIMUM CloudWatch
       `FreeStorageSpace` of the last 15 minutes; unknown is an abort;
    7. the client must report the version the server would install, then
       `CREATE EXTENSION pg_repack` and the client:
       `--no-superuser-check --no-order --table=public.notes
       --wait-timeout=60 --no-kill-backend`;
    8. a watchdog every 10 s: free storage is the lower of CloudWatch (lags
       minutes) and a local projection (free at start minus the growth of
       `pg_database_size` and of the WAL directory since the start), and
       under `abort_free_bytes/0` (3 GiB, the hard floor) aborts; so do the
       flag going `false` or absent, three unknown CloudWatch readings in a
       row, and the 3 h ceiling. The copy's size is logged, never an abort
       reason: disk is the hazard, and concurrent writes legitimately grow a
       copy past a point-in-time estimate (CI run 46803576894 aborted a
       healthy run at +0.6%). Abort is SIGINT (the client cleans up
       itself), then SIGKILL after 60 s;
    9. done when `notes` has a new relfilenode, whatever the client's exit
       (a swap that committed before a late client error is done, never
       repacked again); then the ledger closes. Always: cleanup again.

  Lock bounds (pg_repack 1.5.3): ACCESS EXCLUSIVE only to install the
  trigger and to swap, each attempt under `SET LOCAL lock_timeout` of
  100 ms rising to 1 s, giving up after `--wait-timeout` with
  `--no-kill-backend` (never cancels an app query); the swap replays at most
  `switch_threshold` (100) logged rows under the lock. In between it holds
  SHARE UPDATE EXCLUSIVE, which a migration's DDL would queue behind, and
  every notes query behind that: hence `exclude_run/3`.
  """

  @behaviour Engram.Release.OwnerOneoff

  import SweetXml, only: [sigil_x: 2]

  alias Engram.DataMigrations
  alias Engram.Logger.Metadata
  alias Engram.Release.BootStep
  alias Engram.Release.OwnerOneoff

  require Logger

  @name "notes_repack"
  @version 1
  @flag :notes_repack
  # Every table a run may repack, in lock order (the app writes `notes`
  # before `note_bodies`). Only these names ever reach SQL as identifiers.
  @tables ~w(notes note_bodies)
  @default_tables ["notes"]
  @gib 1024 * 1024 * 1024

  # The disk config, one place: the runbook and the context doc cite
  # abort_free_bytes/0, margin_bytes/0 and need_bytes/1.
  # The HARD in-run floor: below this much free storage the run aborts.
  @abort_free_bytes 3 * @gib
  @margin_bytes div(@gib, 4)
  # WAL retained while writing the copy: the copy again plus record overhead.
  @wal_pct 115

  @wait_timeout_s 60
  @tick_ms 10_000
  @progress_every 6
  @max_run_ms :timer.hours(3)
  @kill_after_ms 60_000
  @free_misses 3
  @stmt_ms 5_000
  # Unset in the short helper commands (`--version`, `kill`). The client
  # itself is a Port, whose `env` can only add (see pg_env/1).
  @no_secrets [{"DATABASE_URL", nil}, {"MIGRATOR_DATABASE_URL", nil}]
  @estimate_ms 300_000

  @doc "The ledger name (of the `notes` repack)."
  def name, do: @name

  @doc """
  One table's ledger name: `notes` keeps the original (its prod run is
  already recorded under it), any other table gets its own.
  """
  @spec name(String.t()) :: String.t()
  def name("notes"), do: @name
  def name(table) when table in @tables, do: @name <> "_" <> table

  @doc "The tables a run may repack."
  @spec tables() :: [String.t()]
  def tables, do: @tables

  @doc """
  The table list from `NOTES_REPACK_TABLES` (comma separated); unset or
  blank is `["notes"]`. Not validated here: `run/2` refuses unknown names.
  """
  @spec parse_tables(String.t() | nil) :: [String.t()]
  def parse_tables(value) do
    value
    |> Engram.RuntimeConfig.csv_list()
    |> case do
      [] -> @default_tables
      tables -> tables
    end
  end

  @doc "The ledger version."
  def version, do: @version

  @doc """
  The session advisory lock a run holds from its first statement to its
  final cleanup. Boot migrations and the boot safety net must win it first.
  """
  @spec lock_key() :: non_neg_integer()
  def lock_key, do: BootStep.lock_key(@name)

  @doc "The in-run abort line: the watchdog aborts below this much free storage."
  # No @spec: dialyzer's :underspecs flags `pos_integer()` against the literal.
  def abort_free_bytes, do: @abort_free_bytes

  @doc "The slack a start keeps above the abort line at the worst-case peak."
  # No @spec: dialyzer's :underspecs flags `pos_integer()` against the literal.
  def margin_bytes, do: @margin_bytes

  @doc """
  The worst-case disk peak of a run, for an `estimate` of the repacked copy:
  the copy, plus the WAL writing it generates if none of it is archived and
  recycled before the swap. Every page of a new relation is WAL-logged once
  (heap and TOAST inserts on fresh pages, a page image per built index page,
  no repeated full-page images), so WAL is the copy plus ~15% record
  overhead (docs/context/backfill-wal-projection.md, applied in
  dropped-column-toast-residue.md).
  """
  @spec peak_bytes(non_neg_integer()) :: non_neg_integer()
  def peak_bytes(estimate), do: estimate + div(estimate * @wal_pct, 100)

  @doc """
  The free storage a run needs to start: the worst-case peak, plus the abort
  line, plus the margin. A start that passes ends the worst case at or above
  the abort line + margin, so the watchdog never has to fire by design.
  """
  @spec need_bytes(non_neg_integer()) :: pos_integer()
  def need_bytes(estimate), do: peak_bytes(estimate) + @abort_free_bytes + @margin_bytes

  @doc """
  The one-off's body (`Engram.Release.OwnerOneoff`). `NOTES_REPACK_EXPECT`
  is the flag value the launching push set (`true`, `false` or `absent`;
  default `true`); `NOTES_REPACK_TABLES` the tables (`parse_tables/1`).
  Returns the exit code, 0 only when the result is what that push asked for:
  `:done` for `true`, `:disabled` (a cleanup-only run) otherwise. Skipped,
  busy, an unreadable flag or an error is 1, so the workflow is never
  falsely green.
  """
  @impl Engram.Release.OwnerOneoff
  def oneoff(repo) do
    result = run(repo, tables: parse_tables(System.get_env("NOTES_REPACK_TABLES")))
    expect = System.get_env("NOTES_REPACK_EXPECT", "true")
    code = exit_code(expect, result)
    log(:info, "exit expect=#{expect} result=#{inspect_result(result)} code=#{code}")
    code
  end

  @doc false
  def exit_code("true", :done), do: 0
  def exit_code(expect, :disabled) when expect in ["false", "absent"], do: 0
  def exit_code(_expect, _result), do: 1

  defp inspect_result({:error, reason}), do: "error:" <> safe(reason)
  defp inspect_result(result), do: inspect(result)

  @doc """
  One run on `repo` (a migrator-credential repo). Returns `:done`,
  `:skipped` (ledger done), `:disabled` (flag false or absent), `:busy` or
  `{:error, reason}`. Over a table list: `:done` when at least one table
  was repacked and every other was skipped, `:skipped` when all were,
  else the first other result.

  `:tables` (default `["notes"]`): the tables to repack, in order, each
  one of `tables/0`; any other name is `{:error, {:unknown_tables, names}}`
  before anything runs.

  Test seams, all optional: `:flag` (a 0-arity fun returning the flag value,
  called at start and every tick), `:free_bytes` (0-arity fun, `{:ok, n}` or
  `{:error, r}`), `:estimate` (`{:ok, n}` instead of measuring),
  `:local_probe` (1-arity fun of the repo, `%{db: n, wal: n | nil, copy: n}`),
  `:pg_repack` (client path), `:install` (1-arity fun of the repo replacing
  the version check and CREATE EXTENSION), `:uninstall` (1-arity fun of the
  repo replacing the extension drop), `:conn_config` (the login the client
  uses, default `repo.config()`), `:tick_ms`, `:max_run_ms`,
  `:kill_after_ms`.
  """
  @spec run(module(), keyword()) :: :done | :skipped | :disabled | :busy | {:error, term()}
  def run(repo, opts \\ []) do
    tables = Keyword.get(opts, :tables, @default_tables)

    case Enum.reject(tables, &(&1 in @tables)) do
      [] when tables != [] -> locked_run(repo, tables, opts)
      unknown -> abort({:unknown_tables, unknown})
    end
  end

  defp locked_run(repo, tables, opts) do
    with_lock(repo, fn ->
      repo.query!("SET row_security = off")
      repo.query!("SET lock_timeout = '5s'")

      try do
        with :ok <- cleanup(repo, opts), do: run_tables(repo, tables, opts)
      after
        _ = cleanup(repo, opts)
        repo.query!("RESET row_security")
        repo.query!("RESET lock_timeout")
      end
    end)
  end

  @doc """
  Runs `fun` on one pinned session holding the run's lock (`lock_key/0`), or
  returns `:busy`. Every owner one-off takes it (`Engram.Release.IndexWindow`
  too), so they never overlap each other or a deploy's migrations.
  """
  @spec with_lock(module(), (-> result)) :: result | :busy when result: term()
  def with_lock(repo, fun) do
    repo.checkout(
      fn ->
        if try_lock(repo) do
          try do
            fun.()
          after
            unlock(repo)
          end
        else
          log(:info, "held by another run or a boot's migrations")
          :busy
        end
      end,
      timeout: :infinity
    )
  end

  defp try_lock(repo) do
    match?(
      %{rows: [[true]]},
      repo.query!("SELECT pg_try_advisory_lock($1)", [lock_key()], log: false)
    )
  end

  defp unlock(repo), do: repo.query!("SELECT pg_advisory_unlock($1)", [lock_key()], log: false)

  # The tables in order, each restored to the safe state (FORCE back on, no
  # extension) before the next starts, so a table never waits NO FORCE'd
  # behind another table's copy.
  defp run_tables(repo, tables, opts) do
    Enum.reduce_while(tables, :skipped, fn table, acc ->
      result = guarded(repo, table, opts)

      case {result, cleanup(repo, opts)} do
        {_result, {:error, _} = error} -> {:halt, error}
        {:skipped, :ok} -> {:cont, acc}
        {:done, :ok} -> {:cont, :done}
        {other, :ok} -> {:halt, other}
      end
    end)
  end

  defp guarded(repo, table, opts) do
    if DataMigrations.done?(name(table), @version) do
      :skipped
    else
      case flag(opts) do
        true -> repack(repo, table, opts)
        :unreadable -> abort(:flag_unreadable)
        _off -> :disabled
      end
    end
  rescue
    e -> abort({:raised, Metadata.safe_reason(e)})
  end

  defp repack(repo, table, opts) do
    started = now()
    exe = Keyword.get_lazy(opts, :pg_repack, fn -> System.find_executable("pg_repack") end)
    {:ok, _} = exclusive!(repo, "ALTER TABLE #{table} NO FORCE ROW LEVEL SECURITY", 15, [table])

    with {:ok, est} <- Keyword.get_lazy(opts, :estimate, fn -> estimate(repo, table) end),
         {:ok, free} <- ensure_disk(est, opts),
         :ok <- Keyword.get(opts, :install, &install/1).(repo) do
      before = relfilenode(repo, table)
      toast_before = toast_bytes(repo, table)

      log(
        :info,
        "started table=#{table} estimate_bytes=#{est} free_bytes=#{free} need_bytes=#{need_bytes(est)} toast_bytes=#{toast_before}"
      )

      ctx = %{
        repo: repo,
        table: table,
        opts: opts,
        started: started,
        est: est,
        free_start: free,
        base: local_probe(repo, opts),
        misses: 0,
        tick: 0
      }

      client_result = client(exe, ctx)
      finish(ctx, client_result, before, toast_before)
    else
      {:error, reason} -> abort(reason)
    end
  end

  # The relfilenode decides, not the exit code: a swap commits atomically,
  # and a client that errors after it (its post-swap drop timing out) has
  # still rewritten the table.
  defp finish(%{repo: repo, table: table, started: started}, client_result, before, toast_before) do
    case {relfilenode(repo, table) != before, client_result} do
      {true, result} ->
        if result != :ok,
          do: log(:warning, "client ended with #{safe(elem(result, 1))} after the swap committed")

        :ok = DataMigrations.mark_done(name(table), @version)

        log(
          :info,
          "done table=#{table} toast_bytes_before=#{toast_before} " <>
            "toast_bytes_after=#{toast_bytes(repo, table)} " <>
            "elapsed_s=#{div(now() - started, 1000)}"
        )

        :done

      {false, :ok} ->
        abort(:not_rewritten)

      {false, {:error, reason}} ->
        abort(reason)
    end
  end

  @doc """
  Restores the safe state: no pg_repack session, no extension (so no
  trigger, log table or half-built copy on disk), FORCE RLS on. Idempotent.
  Run first and last by every run, and by the boot safety net when no run
  holds the lock. Returns `:ok` or `{:error, reason}`; never raises.
  """
  @spec cleanup(module(), keyword()) :: :ok | {:error, term()}
  def cleanup(repo, opts \\ []) do
    repo.query!(
      "SELECT pg_terminate_backend(pid) FROM pg_stat_activity " <>
        "WHERE application_name = 'pg_repack' AND datname = current_database() " <>
        "AND pid <> pg_backend_pid()",
      [],
      log: false
    )

    :ok = Keyword.get(opts, :uninstall, &drop_extension/1).(repo)

    # Every table a run may touch, not only this run's list: the boot safety
    # net does not know which table a dead run was on.
    for table <- @tables, force_off?(repo, table) do
      {:ok, _} = exclusive!(repo, "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY", 15, [table])
      log(:info, "#{table} FORCE ROW LEVEL SECURITY restored")
    end

    :ok
  rescue
    e -> abort({:cleanup, Metadata.safe_reason(e)})
  end

  @doc false
  # Public for the CI test's privileged uninstall seam. Locks the tables
  # holding the client's trigger (`notes` when none does, as before).
  def drop_extension(repo) do
    if extension?(repo),
      do:
        ok(
          exclusive!(repo, "DROP EXTENSION IF EXISTS pg_repack CASCADE", 15, trigger_tables(repo))
        ),
      else: :ok
  end

  # The tables of `tables/0` (in lock order) carrying a trigger whose
  # function lives in the extension's `repack` schema.
  defp trigger_tables(repo) do
    %{rows: rows} =
      repo.query!(
        "SELECT DISTINCT c.relname FROM pg_trigger t " <>
          "JOIN pg_class c ON c.oid = t.tgrelid " <>
          "JOIN pg_proc p ON p.oid = t.tgfoid " <>
          "JOIN pg_namespace n ON n.oid = p.pronamespace AND n.nspname = 'repack' " <>
          "WHERE c.relnamespace = 'public'::regnamespace",
        [],
        log: false
      )

    case Enum.filter(@tables, &([&1] in rows)) do
      [] -> @default_tables
      tables -> tables
    end
  end

  defp ok({:ok, _}), do: :ok

  defp extension?(repo) do
    repo.query!("SELECT 1 FROM pg_extension WHERE extname = 'pg_repack'", [], log: false).rows !=
      []
  end

  defp force_off?(repo, table) do
    %{rows: [[forced]]} =
      repo.query!("SELECT relforcerowsecurity FROM pg_class WHERE oid = to_regclass($1)", [
        rel(table)
      ])

    not forced
  end

  # An ACCESS EXCLUSIVE statement on `tables` (default `notes`; or one that
  # needs it, like dropping the extension, which removes the trigger on the
  # repacked table). Each attempt is ONE transaction that takes the tables
  # first, then runs `sql`:
  # dropping the extension without it takes the log table first and then
  # waits for `notes`, while an app write holding `notes` waits for the log
  # table through the trigger, and the deadlock detector may cancel the APP
  # write (pg_repack takes the table first for the same reason). The lock
  # wait is `SET LOCAL lock_timeout` rising 100 ms per attempt to 2 s, so
  # writers queue behind an attempt for at most 2 s; 15 attempts, then an
  # error line and a raise. Everything is SET LOCAL: nothing reaches the
  # session (the migrator's must keep no lock_timeout). Returns `sql`'s
  # result.
  @doc false
  def exclusive!(repo, sql, attempts \\ 15, tables \\ @default_tables) do
    [] = tables -- @tables
    exclusive_try!(repo, sql, attempts, Enum.map_join(tables, ", ", &("public." <> &1)), 1)
  end

  defp exclusive_try!(repo, sql, attempts, locked, i) do
    result =
      repo.transaction(fn ->
        repo.query!("SET LOCAL lock_timeout = #{min(2_000, i * 100)}")
        repo.query!("SET LOCAL statement_timeout = 30000")

        with {:ok, _} <- repo.query("LOCK TABLE #{locked} IN ACCESS EXCLUSIVE MODE"),
             {:ok, res} <- repo.query(sql, [], timeout: 35_000) do
          res
        else
          {:error, e} -> repo.rollback(e)
        end
      end)

    case result do
      {:ok, res} ->
        {:ok, res}

      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} when i < attempts ->
        exclusive_try!(repo, sql, attempts, locked, i + 1)

      {:error, e} ->
        log(
          :error,
          "gave up on #{sql |> String.split() |> Enum.take(3) |> Enum.join(" ")} after #{i} attempts reason=#{Metadata.safe_reason(e)}"
        )

        raise e
    end
  end

  @doc """
  The boot safety net (`Engram.Release.migrate/0`, every task start, both
  roles). When no run holds the run's lock (`held: true`: the caller already
  holds it; otherwise it is tried here), finds a dead run's leftovers (FORCE
  off, the extension, pg_repack sessions), logs them at error and runs
  `cleanup/2`. A run holding the lock is left alone: re-forcing or dropping
  under a live run would break its copy or replay. Returns `:ok` (nothing
  left over), `:cleaned`, `:busy` or `:error`. Never raises.
  """
  @spec ensure_forced(module(), keyword()) :: :ok | :cleaned | :busy | :error
  def ensure_forced(repo, opts \\ []) do
    repo.checkout(fn ->
      if Keyword.get(opts, :held, false) do
        clean_leftovers(repo)
      else
        case try_lock(repo) do
          true ->
            try do
              clean_leftovers(repo)
            after
              unlock(repo)
            end

          false ->
            log(:info, "boot check skipped: a run holds the lock")
            :busy
        end
      end
    end)
  rescue
    e ->
      log(:error, "boot check failed reason=#{Metadata.safe_reason(e)}")
      :error
  end

  defp clean_leftovers(repo) do
    sessions =
      repo.query!(
        "SELECT count(*) FROM pg_stat_activity " <>
          "WHERE application_name = 'pg_repack' AND datname = current_database()",
        [],
        log: false
      ).rows

    leftovers = [
      force_off: Enum.any?(@tables, &force_off?(repo, &1)),
      extension: extension?(repo),
      sessions: sessions != [[0]]
    ]

    if Enum.any?(leftovers, &elem(&1, 1)) do
      found = for {k, true} <- leftovers, do: k

      log(
        :error,
        "boot check found a dead run's leftovers #{Enum.join(found, ",")} with no run; cleaning up"
      )

      case cleanup(repo) do
        :ok -> :cleaned
        {:error, _} -> :error
      end
    else
      :ok
    end
  end

  @doc """
  For `Engram.Release.migrate/0`: tries the run's lock on a session of its
  own (`config` is the migrator's) and holds it while `fun` runs, so a run
  cannot start under a deploy's migrations. If a run holds it and
  `pending?` says migrations are pending, it refuses: DDL on `notes` would
  queue behind the run's SHARE UPDATE EXCLUSIVE and every notes query
  behind the DDL, for the rest of the run. That raises, so the eval exits
  non-zero, the task never starts and the deploy stops loudly; old tasks
  keep serving. `fun` gets whether the lock is held.
  """
  @spec exclude_run(keyword(), (-> boolean()), (boolean() -> result)) :: result
        when result: term()
  def exclude_run(config, pending?, fun) do
    Engram.Release.with_lock_session(config, fn conn ->
      held =
        match?(
          %{rows: [[true]]},
          Postgrex.query!(conn, "SELECT pg_try_advisory_lock($1)", [lock_key()])
        )

      if not held and pending?.() do
        log(
          :error,
          "a notes repack is running; refusing to migrate until it ends (or an index window, same lock; the deploy fails; retry after the run)"
        )

        raise "notes repack running: migrations refused"
      end

      fun.(held)
    end)
  end

  # `true`, `false`, `:absent` or `:unreadable`.
  defp flag(opts) do
    {source, [value]} =
      case Keyword.fetch(opts, :flag) do
        {:ok, fun} -> {"opts", [fun.()]}
        :error -> OwnerOneoff.read_flags([@flag])
      end

    log(:info, "flags read source=#{source} value=#{value}")
    value
  end

  # Heap + indexes as they are now (the rebuilt ones are smaller) + every
  # live varlena value's stored size (inline values counted twice): an upper
  # bound on what the copy writes. Reads each row's TOAST pointer, never the
  # TOAST value. Needs every row visible, hence after NO FORCE.
  defp estimate(repo, table) do
    %{rows: cols} =
      repo.query!(
        "SELECT quote_ident(attname) FROM pg_attribute WHERE attrelid = '#{rel(table)}'::regclass " <>
          "AND attnum > 0 AND NOT attisdropped AND attlen = -1 ORDER BY attnum"
      )

    live =
      case cols do
        [] -> "0"
        _ -> Enum.map_join(cols, " + ", fn [c] -> "coalesce(pg_column_size(#{c}), 0)" end)
      end

    sql =
      "SELECT (pg_relation_size('#{rel(table)}') + pg_indexes_size('#{rel(table)}') + " <>
        "coalesce((SELECT sum(#{live}) FROM ONLY #{rel(table)}), 0))::bigint"

    case timed(repo, sql, @estimate_ms) do
      {:ok, %{rows: [[n]]}} -> {:ok, n}
      {:error, e} -> {:error, {:estimate, Metadata.safe_reason(e)}}
    end
  end

  @doc """
  The disk check before a rewrite of `est` bytes: `{:ok, free}` when free
  storage covers `need_bytes/1`, else `{:error, reason}`. Unknown free storage
  is an error, never a guess. Shared with `Engram.Release.IndexWindow`.
  """
  @spec ensure_disk(non_neg_integer(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def ensure_disk(est, opts) do
    need = need_bytes(est)

    case free_bytes(opts) do
      {:ok, free} when free < need -> {:error, {:low_disk, free, need}}
      other -> other
    end
  end

  defp free_bytes(opts) do
    case Keyword.fetch(opts, :free_bytes) do
      {:ok, fun} -> fun.()
      :error -> cloudwatch_free_bytes()
    end
  end

  # The MINIMUM FreeStorageSpace datapoint of the last 15 minutes, signed
  # with ex_aws's credentials (the app IAM user, as for S3 and KMS; the grant
  # is engram-infra `notes_repack.tf`). No datapoint is an error: the run
  # never guesses free disk.
  defp cloudwatch_free_bytes do
    case System.get_env("NOTES_REPACK_RDS_INSTANCE") do
      id when id in [nil, ""] ->
        {:error, :no_rds_instance}

      id ->
        stop = DateTime.utc_now()

        params = %{
          "Action" => "GetMetricStatistics",
          "Version" => "2010-08-01",
          "Namespace" => "AWS/RDS",
          "MetricName" => "FreeStorageSpace",
          "Dimensions.member.1.Name" => "DBInstanceIdentifier",
          "Dimensions.member.1.Value" => id,
          "StartTime" => DateTime.to_iso8601(DateTime.add(stop, -900)),
          "EndTime" => DateTime.to_iso8601(stop),
          "Period" => "60",
          "Statistics.member.1" => "Minimum"
        }

        %ExAws.Operation.Query{
          service: :monitoring,
          action: :get_metric_statistics,
          params: params
        }
        |> ExAws.request()
        |> case do
          {:ok, %{body: body}} -> min_datapoint(body)
          {:error, e} -> {:error, {:cloudwatch, Metadata.safe_reason(e)}}
        end
    end
  rescue
    e -> {:error, {:cloudwatch, Metadata.safe_reason(e)}}
  end

  @doc false
  def min_datapoint(xml) do
    xml
    |> SweetXml.xpath(~x"//Datapoints/member/Minimum/text()"ls)
    |> Enum.flat_map(fn v ->
      case Float.parse(v) do
        {f, _} -> [f]
        :error -> []
      end
    end)
    |> case do
      [] -> {:error, :no_datapoints}
      values -> {:ok, values |> Enum.min() |> trunc()}
    end
  end

  # What the database itself sees growing, read every tick: the database
  # size, the WAL directory (needs pg_monitor; nil without it) and the new
  # copy in the `repack` schema. Cheap catalog reads.
  defp local_probe(repo, opts) do
    case Keyword.fetch(opts, :local_probe) do
      {:ok, fun} -> fun.(repo)
      :error -> db_probe(repo)
    end
  end

  defp db_probe(repo) do
    %{rows: [[db, copy]]} =
      repo.query!(
        "SELECT pg_database_size(current_database())::bigint, " <>
          "(SELECT coalesce(sum(pg_total_relation_size(c.oid)), 0)::bigint FROM pg_class c " <>
          "JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'repack' " <>
          "AND c.relkind = 'r' AND c.relname LIKE 'table\\_%')",
        [],
        log: false
      )

    wal =
      case timed(repo, "SELECT sum(size)::bigint FROM pg_ls_waldir()", @stmt_ms) do
        {:ok, %{rows: [[n]]}} -> n
        _ -> nil
      end

    %{db: db, wal: wal, copy: copy}
  end

  # pg_repack refuses a library/extension version other than its own; check
  # before installing anything, against what CREATE EXTENSION would install.
  @doc false
  # Public for the CI test, which installs as a temporarily elevated owner.
  # The command is the literal `pg_repack` on PATH (the release image puts
  # the pinned client in /usr/local/bin), never a variable: no caller can
  # point it at another program.
  def install(repo) do
    %{rows: rows} =
      repo.query!("SELECT default_version FROM pg_available_extensions WHERE name = 'pg_repack'")

    with [[server]] <- rows,
         {out, 0} <-
           System.cmd("pg_repack", ["--version"], stderr_to_stdout: true, env: @no_secrets),
         true <- String.trim(out) == "pg_repack " <> server do
      stmt!(repo, "CREATE EXTENSION IF NOT EXISTS pg_repack")
    else
      _ -> {:error, {:version_mismatch, rows}}
    end
  rescue
    e -> {:error, {:client, Metadata.safe_reason(e)}}
  end

  defp client(exe, ctx) do
    args = [
      "--no-superuser-check",
      "--no-order",
      "--table=#{rel(ctx.table)}",
      "--wait-timeout=#{@wait_timeout_s}",
      "--no-kill-backend"
    ]

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 2048},
        args: args,
        env: pg_env(Keyword.get_lazy(ctx.opts, :conn_config, fn -> ctx.repo.config() end))
      ])

    schedule(ctx)
    watch(port, ctx)
  end

  defp schedule(ctx),
    do: Process.send_after(self(), :notes_repack_tick, Keyword.get(ctx.opts, :tick_ms, @tick_ms))

  defp watch(port, ctx) do
    receive do
      {^port, {:data, {_, line}}} ->
        log(client_level(line), "pg_repack: " <> scrub(line))
        watch(port, ctx)

      {^port, {:exit_status, 0}} ->
        flush_tick()
        :ok

      {^port, {:exit_status, n}} ->
        flush_tick()
        {:error, {:exit_status, n}}

      :notes_repack_tick ->
        case safe_check(ctx) do
          {:ok, ctx} ->
            schedule(ctx)
            watch(port, ctx)

          {:abort, reason} ->
            interrupt(port, Keyword.get(ctx.opts, :kill_after_ms, @kill_after_ms))
            {:error, reason}
        end
    end
  end

  defp flush_tick do
    receive do
      :notes_repack_tick -> :ok
    after
      0 -> :ok
    end
  end

  # A check that raises (the run's session dropped) must not orphan the
  # client: it aborts like any other check.
  defp safe_check(ctx) do
    check(ctx)
  rescue
    e -> {:abort, {:watchdog, Metadata.safe_reason(e)}}
  end

  # Free storage now = the lower of CloudWatch (minutes behind) and the
  # local projection (free at start minus what the database and its WAL grew
  # since); either below the abort line aborts.
  defp check(ctx) do
    elapsed = now() - ctx.started
    cw = free_bytes(ctx.opts)
    probe = local_probe(ctx.repo, ctx.opts)
    projected = ctx.free_start - growth(ctx.base, probe)
    misses = if match?({:ok, _}, cw), do: 0, else: ctx.misses + 1

    free =
      case cw do
        {:ok, b} -> min(b, projected)
        _unknown -> projected
      end

    ctx = %{ctx | misses: misses, tick: ctx.tick + 1}

    if rem(ctx.tick, @progress_every) == 0,
      do:
        log(
          :info,
          "progress elapsed_s=#{div(elapsed, 1000)} free_bytes=#{free} cloudwatch=#{inspect_free(cw)} " <>
            "copy_bytes=#{probe.copy} db_growth_bytes=#{probe.db - ctx.base.db}"
        )

    cond do
      elapsed > Keyword.get(ctx.opts, :max_run_ms, @max_run_ms) -> {:abort, :max_runtime}
      flag(ctx.opts) in [false, :absent] -> {:abort, :flag_off}
      free < @abort_free_bytes -> {:abort, {:low_disk_during_run, free}}
      misses >= @free_misses -> {:abort, :free_storage_unknown}
      true -> {:ok, ctx}
    end
  end

  defp growth(base, probe) do
    wal =
      if is_integer(base.wal) and is_integer(probe.wal), do: max(probe.wal - base.wal, 0), else: 0

    max(probe.db - base.db, 0) + wal
  end

  defp inspect_free({:ok, b}), do: b
  defp inspect_free({:error, r}), do: "unknown(#{Metadata.safe_reason(r)})"

  # SIGINT: the client's handler cleans up its trigger and tables. A client
  # still running `kill_after_ms` later is killed, and the cleanup that
  # follows (`cleanup/2`, which also ends its server sessions) does the rest.
  defp interrupt(port, kill_after_ms) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        _ = signal("INT", pid)

        receive do
          {^port, {:exit_status, _}} -> :ok
        after
          kill_after_ms ->
            log(:warning, "client ignored SIGINT for #{kill_after_ms} ms; killing it")
            _ = signal("KILL", pid)

            receive do
              {^port, {:exit_status, _}} -> :ok
            after
              5_000 -> :ok
            end
        end

      nil ->
        :ok
    end
  end

  # The shell builtin: the runtime image has no `kill` binary (procps).
  defp signal(sig, pid) when is_integer(pid),
    do: System.cmd("sh", ["-c", "kill -#{sig} #{pid}"], env: @no_secrets)

  # The libpq environment for the client, from the repo's own config: the
  # password never reaches argv, and TLS follows the repo's `:ssl`
  # (`Engram.RuntimeConfig.database_ssl/2`): verify_peer is verify-full
  # against the repo's CA file (DATABASE_SSL_CA_FILE) or else the OS trust
  # store, any other TLS is require. A Port's `env`
  # ADDS to the parent's environment: the client also inherits the eval's
  # (same container, same secrets; nothing new is exposed).
  @doc false
  def pg_env(config) do
    ssl =
      case config[:ssl] do
        opts when is_list(opts) ->
          if opts[:verify] == :verify_peer,
            do: [
              {"PGSSLMODE", "verify-full"},
              {"PGSSLROOTCERT", opts[:cacertfile] || "/etc/ssl/certs/ca-certificates.crt"}
            ],
            else: [{"PGSSLMODE", "require"}]

        true ->
          [{"PGSSLMODE", "require"}]

        _ ->
          [{"PGSSLMODE", "prefer"}]
      end

    ([
       {"PGHOST", config[:hostname]},
       {"PGPORT", config[:port] || 5432},
       {"PGUSER", config[:username]},
       {"PGPASSWORD", config[:password]},
       {"PGDATABASE", config[:database]},
       {"PGAPPNAME", "pg_repack"},
       {"PGOPTIONS", "-c row_security=off"}
     ] ++ ssl)
    |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(to_string(v))} end)
  end

  # The client's own severity, so its ERROR and WARNING lines reach Loki
  # (and a failing test's log) at theirs.
  @doc false
  def client_level(line) do
    cond do
      line =~ ~r/\b(ERROR|FATAL|PANIC)\b/ -> :error
      # NOTICE carries "Waiting for N transactions to finish. First PID: n":
      # the swap is stuck behind an older open transaction.
      line =~ ~r/\b(WARNING|NOTICE)\b/ -> :warning
      true -> :info
    end
  end

  # pg_repack's error lines can carry a DETAIL with key values; keep the
  # sentence, drop the detail.
  defp scrub(line), do: line |> String.split("DETAIL") |> hd() |> String.slice(0, 300)

  defp relfilenode(repo, table) do
    %{rows: [[n]]} =
      repo.query!("SELECT relfilenode FROM pg_class WHERE oid = to_regclass($1)", [rel(table)])

    n
  end

  defp toast_bytes(repo, table) do
    %{rows: [[n]]} =
      repo.query!(
        "SELECT coalesce(pg_total_relation_size(reltoastrelid), 0) FROM pg_class " <>
          "WHERE oid = to_regclass($1)",
        [rel(table)]
      )

    n
  end

  # A table's qualified name. Only `tables/0` names: they reach SQL as
  # identifiers in the estimate and the client's `--table`.
  defp rel(table) when table in @tables, do: "public." <> table

  defp stmt!(repo, sql) do
    case timed(repo, sql, @stmt_ms) do
      {:ok, _} -> :ok
      {:error, e} -> raise e
    end
  end

  defp timed(repo, sql, ms) do
    repo.query!("SET statement_timeout = #{ms}")

    try do
      repo.query(sql, [], timeout: ms + 5_000)
    after
      repo.query!("RESET statement_timeout")
    end
  end

  defp abort(reason) do
    log(:error, "aborted reason=#{safe(reason)}")
    {:error, reason}
  end

  @doc false
  # An abort reason as log text. Shared with `Engram.Release.IndexWindow`.
  @spec safe(term()) :: String.t()
  def safe({:low_disk, free, need}), do: "low_disk free_bytes=#{free} need_bytes=#{need}"
  def safe({:low_disk_during_run, free}), do: "low_disk_during_run free_bytes=#{free}"

  def safe({:version_mismatch, rows}), do: "version_mismatch server=#{inspect(rows)}"
  def safe({:exit_status, n}), do: "exit_status #{n}"
  def safe({:unknown_tables, names}), do: "unknown_tables #{inspect(names)}"
  def safe({tag, detail}) when is_atom(tag) and is_binary(detail), do: "#{tag} #{detail}"
  def safe(reason), do: Metadata.safe_reason(reason)

  defp log(level, msg) do
    Logger.log(
      level,
      "#{@name} #{msg}",
      Metadata.with_category(level, :boot, migration: @name, version: @version)
    )
  end

  defp now, do: System.monotonic_time(:millisecond)
end
