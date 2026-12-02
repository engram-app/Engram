defmodule Engram.Release.NotesRepack do
  @moduledoc """
  One online rewrite of `notes` with `pg_repack`, to give back the TOAST
  bytes of its dropped columns (docs/context/dropped-column-toast-residue.md).

  Not a boot step and not an Oban job: it needs the table owner (the
  migrator login), which only the entrypoint's evals hold (`entrypoint.sh`
  unsets it before the BEAM starts), and it runs for minutes. So
  `entrypoint.sh notes-repack` runs `main/0` as its own eval in a one-off
  ECS task, launched by engram-infra's `prod-notes-repack.yml` when a
  reviewed flags PR changes `notes_repack`. Self-host never runs it.

  A run, in order (`run/2`):

    1. a session advisory lock (one run at a time; a second exits `:busy`);
    2. recovery, whatever the flag says: terminate leftover `pg_repack`
       sessions, `DROP EXTENSION IF EXISTS pg_repack CASCADE` (removes a
       killed run's trigger and log table, per the pg_repack docs), and put
       `FORCE ROW LEVEL SECURITY` back on `notes`;
    3. the ledger (`notes_repack` v#{1}): done means stop;
    4. the flag `notes_repack` (flags-only, default OFF): anything but `true`
       stops here;
    5. `NO FORCE ROW LEVEL SECURITY`: the owner is subject to FORCE RLS and
       would copy zero rows. The session and the client both run with
       `row_security = off`, so a policy that still applied raises instead
       of silently filtering the copy;
    6. the disk check: free storage must be at least `need_bytes/1` =
       max(`min_free_bytes/0` (4.5 GiB), 1.2 x the worst-case peak). The
       peak (`peak_bytes/1`) is the repacked copy (heap + indexes + every
       live varlena value, an upper bound measured at run time) plus all of
       the WAL that writing it generates, retained (the copy again, +15%);
       free storage is the MINIMUM CloudWatch `FreeStorageSpace` over the
       last 15 minutes (Postgres cannot see RDS free disk). Unknown is an
       abort;
    7. the client must report the version the server would install;
    8. `CREATE EXTENSION pg_repack`, then the client:
       `--no-superuser-check --no-order --table=public.notes
       --wait-timeout=#{60} --no-kill-backend`;
    9. a watchdog every minute: progress line, the flag (`false` aborts),
       free storage (under 1.5 GiB aborts), a 3 h ceiling. Abort is SIGINT,
       on which the client cleans up itself;
   10. success only if the client exited 0 AND `notes` has a new
       relfilenode; then the ledger closes. Always: recovery again (step 2).

  A run that dies uncleanly leaves FORCE off until the next repack task or
  the next app boot: `ensure_forced/1`, the boot safety net, restores it
  when no run holds the lock.

  Lock bounds (pg_repack 1.5.3): ACCESS EXCLUSIVE only to install the
  trigger and to swap, each attempt under `SET LOCAL lock_timeout` of
  100 ms rising to 1 s, giving up after `--wait-timeout` with
  `--no-kill-backend` (never cancels an app query); the swap replays at most
  `switch_threshold` (100) logged rows under the lock. In between it holds
  SHARE UPDATE EXCLUSIVE: DML runs, DDL on `notes` (a deploy's migrations)
  waits. Our own statements run under a 5 s `lock_timeout`.
  """

  import SweetXml, only: [sigil_x: 2]

  alias Engram.DataMigrations
  alias Engram.Logger.Metadata
  alias Engram.Release.BootStep

  require Logger

  @name "notes_repack"
  @version 1
  @flag :notes_repack
  @gib 1024 * 1024 * 1024
  # The one disk floor: the runbook and the context doc cite min_free_bytes/0.
  @min_free_bytes div(9 * @gib, 2)
  @abort_free_bytes div(3 * @gib, 2)
  @wait_timeout_s 60
  @watch_ms 60_000
  @max_run_ms :timer.hours(3)
  @stmt_ms 5_000
  @estimate_ms 300_000
  # Unset in every child but the client, which gets its login via `pg_env/1`.
  @no_secrets [{"DATABASE_URL", nil}, {"MIGRATOR_DATABASE_URL", nil}]

  @doc "The ledger name."
  def name, do: @name

  @doc "The ledger version."
  def version, do: @version

  @doc """
  The session advisory lock a run holds for its whole length (recovery
  included), and which `ensure_forced/1` must win before touching `notes`.
  """
  @spec lock_key() :: integer()
  def lock_key, do: BootStep.lock_key(@name)

  @doc """
  The boot safety net (`Engram.Release.migrate/0`, every task start, both
  roles): puts `FORCE ROW LEVEL SECURITY` back on `notes` when a run died
  without its own recovery (task killed, OOM). Only when it wins the run's
  advisory lock: re-forcing under a live run would make its copy or log
  replay miss rows. Finding FORCE off with no run going is an error line.
  Returns `:ok` (FORCE on), `:restored`, `:busy` (a run holds the lock) or
  `:error`. Never raises; never fails boot.
  """
  @spec ensure_forced(module()) :: :ok | :restored | :busy | :error
  def ensure_forced(repo) do
    repo.checkout(fn ->
      case repo.query!("SELECT pg_try_advisory_lock($1)", [lock_key()], log: false) do
        %{rows: [[true]]} ->
          try do
            restore_force(repo)
          after
            repo.query!("SELECT pg_advisory_unlock($1)", [lock_key()], log: false)
          end

        _ ->
          log(:info, "boot check skipped: a run holds the lock")
          :busy
      end
    end)
  rescue
    e ->
      log(:error, "boot check failed reason=#{Metadata.safe_reason(e)}")
      :error
  end

  defp restore_force(repo) do
    if force_off?(repo) do
      log(:error, "boot check found notes FORCE ROW LEVEL SECURITY off with no run; restoring")
      repo.query!("SET lock_timeout = '5s'")

      try do
        :ok = stmt!(repo, "ALTER TABLE notes FORCE ROW LEVEL SECURITY")
      after
        repo.query!("RESET lock_timeout")
      end

      :restored
    else
      :ok
    end
  end

  @doc """
  The eval entry (`entrypoint.sh notes-repack`): starts the repo on the
  migrator login, runs, and halts 0 (done, skipped, disabled, busy) or 1.
  """
  def main do
    _ = Application.load(:engram)
    {:ok, _} = Application.ensure_all_started([:req, :ex_aws, :sweet_xml])
    repo = Engram.Repo

    Application.put_env(
      :engram,
      repo,
      Engram.Release.migrator_config(Application.get_env(:engram, repo, []))
    )

    {:ok, result, _} = Ecto.Migrator.with_repo(repo, &run/1, pool_size: 3)
    System.halt(if match?({:error, _}, result), do: 1, else: 0)
  end

  @doc """
  One run on `repo` (a migrator-credential repo). Returns `:done`,
  `:skipped` (ledger done), `:disabled` (flag not true), `:busy` or
  `{:error, reason}`. `opts` (tests): `:flags` (a parsed flags map instead of
  the source), `:free_bytes` (a 0-arity fun returning `{:ok, bytes}` or
  `{:error, reason}`), `:pg_repack` (the client path), `:watch_ms`.
  """
  @spec run(module(), keyword()) :: :done | :skipped | :disabled | :busy | {:error, term()}
  def run(repo, opts \\ []) do
    repo.checkout(
      fn ->
        key = lock_key()

        case repo.query!("SELECT pg_try_advisory_lock($1)", [key], log: false) do
          %{rows: [[true]]} ->
            try do
              repo.query!("SET row_security = off")
              repo.query!("SET lock_timeout = '5s'")
              with :ok <- recover(repo), do: guarded(repo, opts)
            after
              _ = recover(repo)
              repo.query!("RESET row_security")
              repo.query!("RESET lock_timeout")
              repo.query!("SELECT pg_advisory_unlock($1)", [key], log: false)
            end

          _ ->
            log(:info, "held by another run")
            :busy
        end
      end,
      timeout: :infinity
    )
  end

  defp guarded(repo, opts) do
    cond do
      DataMigrations.done?(@name, @version) -> :skipped
      flag(opts) != true -> :disabled
      true -> repack(repo, opts)
    end
  rescue
    e -> abort({:raised, Metadata.safe_reason(e)})
  end

  defp repack(repo, opts) do
    started = now()
    exe = Keyword.get_lazy(opts, :pg_repack, fn -> System.find_executable("pg_repack") end)
    :ok = stmt!(repo, "ALTER TABLE notes NO FORCE ROW LEVEL SECURITY")

    with {:ok, est} <- estimate(repo),
         {:ok, free} <- free_bytes(opts),
         :ok <- enough_disk(free, est),
         :ok <- client_matches(repo, exe) do
      :ok = stmt!(repo, "CREATE EXTENSION IF NOT EXISTS pg_repack")
      before = relfilenode(repo)
      toast_before = toast_bytes(repo)
      log(:info, "started estimate_bytes=#{est} free_bytes=#{free} toast_bytes=#{toast_before}")

      case client(repo, exe, opts, started) do
        :ok -> finish(repo, before, toast_before, started)
        {:error, reason} -> abort(reason)
      end
    else
      {:error, reason} -> abort(reason)
    end
  end

  defp finish(repo, before, toast_before, started) do
    if relfilenode(repo) == before do
      abort(:not_rewritten)
    else
      :ok = DataMigrations.mark_done(@name, @version)

      log(
        :info,
        "done toast_bytes_before=#{toast_before} toast_bytes_after=#{toast_bytes(repo)} " <>
          "elapsed_s=#{div(now() - started, 1000)}"
      )

      :done
    end
  end

  # Restores the safe state: no pg_repack session, no extension (so no
  # trigger or log table on `notes`), FORCE RLS on. Idempotent; run first
  # and last by every run. The terminate also ends a killed client's server
  # sessions, which would otherwise hold their locks for the copy's length.
  defp recover(repo) do
    repo.query!(
      "SELECT pg_terminate_backend(pid) FROM pg_stat_activity " <>
        "WHERE application_name = 'pg_repack' AND pid <> pg_backend_pid()",
      [],
      log: false
    )

    :ok = stmt!(repo, "DROP EXTENSION IF EXISTS pg_repack CASCADE")

    if force_off?(repo) do
      :ok = stmt!(repo, "ALTER TABLE notes FORCE ROW LEVEL SECURITY")
      log(:info, "notes FORCE ROW LEVEL SECURITY restored")
    end

    :ok
  rescue
    e -> abort({:recover, Metadata.safe_reason(e)})
  end

  defp force_off?(repo) do
    %{rows: [[forced]]} =
      repo.query!("SELECT relforcerowsecurity FROM pg_class WHERE oid = 'public.notes'::regclass")

    not forced
  end

  # `true`, `false`, `:absent` or `:unreadable`. Only `true` starts a run;
  # `false` or `:absent` stops one (an unreadable source does not).
  defp flag(opts) do
    {source, value} =
      case Keyword.fetch(opts, :flags) do
        {:ok, flags} -> {"opts", Map.get(flags, @flag, :absent)}
        :error -> read_flag()
      end

    log(:info, "flags read source=#{source} value=#{value}")
    value
  end

  defp read_flag do
    case BootStep.read_flags() do
      {:ok, source, flags} -> {source, Map.get(flags, @flag, :absent)}
      :none -> {"none", :absent}
      {:error, source, _reason} -> {source, :unreadable}
    end
  end

  # Heap + indexes as they are now (the rebuilt ones are smaller) + every
  # live varlena value's stored size (inline values counted twice): an upper
  # bound on what the copy writes. Reads each row's TOAST pointer, never the
  # TOAST value. Needs every row visible, hence after NO FORCE.
  defp estimate(repo) do
    %{rows: cols} =
      repo.query!(
        "SELECT quote_ident(attname) FROM pg_attribute WHERE attrelid = 'public.notes'::regclass " <>
          "AND attnum > 0 AND NOT attisdropped AND attlen = -1 ORDER BY attnum"
      )

    live =
      case cols do
        [] -> "0"
        _ -> Enum.map_join(cols, " + ", fn [c] -> "coalesce(pg_column_size(#{c}), 0)" end)
      end

    sql =
      "SELECT (pg_relation_size('public.notes') + pg_indexes_size('public.notes') + " <>
        "coalesce((SELECT sum(#{live}) FROM ONLY public.notes), 0))::bigint"

    case timed(repo, sql, @estimate_ms) do
      {:ok, %{rows: [[n]]}} -> {:ok, n}
      {:error, e} -> {:error, {:estimate, Metadata.safe_reason(e)}}
    end
  end

  @doc "The floor under any start: 4.5 GiB of free storage."
  @spec min_free_bytes() :: pos_integer()
  def min_free_bytes, do: @min_free_bytes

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
  def peak_bytes(estimate), do: estimate + div(estimate * 115, 100)

  @doc "The free storage a run needs: max(`min_free_bytes/0`, 1.2 x `peak_bytes/1`)."
  @spec need_bytes(non_neg_integer()) :: non_neg_integer()
  def need_bytes(estimate), do: max(@min_free_bytes, div(peak_bytes(estimate) * 12, 10))

  defp enough_disk(free, est) do
    need = need_bytes(est)
    if free >= need, do: :ok, else: {:error, {:low_disk, free, need}}
  end

  defp free_bytes(opts) do
    case Keyword.fetch(opts, :free_bytes) do
      {:ok, fun} -> fun.()
      :error -> cloudwatch_free_bytes()
    end
  end

  # The MINIMUM FreeStorageSpace datapoint of the last 15 minutes, signed
  # with ex_aws's credentials (the app IAM user, as for S3 and KMS; the grant
  # is engram-infra `rds.tf` `app_read_rds_free_storage`). No datapoint is an
  # error: the run never guesses free disk.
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

  # pg_repack refuses a library/extension version other than its own; check
  # before installing anything, against what CREATE EXTENSION would install.
  defp client_matches(repo, exe) do
    %{rows: rows} =
      repo.query!("SELECT default_version FROM pg_available_extensions WHERE name = 'pg_repack'")

    with [[server]] <- rows,
         true <- is_binary(exe),
         {out, 0} <- System.cmd(exe, ["--version"], stderr_to_stdout: true, env: @no_secrets),
         true <- String.trim(out) == "pg_repack " <> server do
      :ok
    else
      _ -> {:error, {:version_mismatch, rows, exe}}
    end
  rescue
    e -> {:error, {:client, Metadata.safe_reason(e)}}
  end

  defp client(repo, exe, opts, started) do
    args = [
      "--no-superuser-check",
      "--no-order",
      "--table=public.notes",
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
        env: pg_env(repo.config())
      ])

    every = Keyword.get(opts, :watch_ms, @watch_ms)
    Process.send_after(self(), :notes_repack_watch, every)
    watch(port, %{repo: repo, opts: opts, started: started, every: every})
  end

  defp watch(port, ctx) do
    receive do
      {^port, {:data, {_, line}}} ->
        log(:info, "pg_repack: " <> scrub(line))
        watch(port, ctx)

      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, n}} ->
        {:error, {:exit_status, n}}

      :notes_repack_watch ->
        case check(ctx) do
          :ok ->
            Process.send_after(self(), :notes_repack_watch, ctx.every)
            watch(port, ctx)

          {:abort, reason} ->
            interrupt(port)
            {:error, reason}
        end
    end
  end

  defp check(ctx) do
    elapsed = now() - ctx.started
    free = free_bytes(ctx.opts)

    log(
      :info,
      "progress elapsed_s=#{div(elapsed, 1000)} free=#{inspect_free(free)} #{progress(ctx.repo)}"
    )

    cond do
      elapsed > @max_run_ms -> {:abort, :max_runtime}
      flag(ctx.opts) in [false, :absent] -> {:abort, :flag_off}
      match?({:ok, b} when b < @abort_free_bytes, free) -> {:abort, {:low_disk_during_run, free}}
      true -> :ok
    end
  end

  defp inspect_free({:ok, b}), do: b
  defp inspect_free({:error, r}), do: "unknown(#{Metadata.safe_reason(r)})"

  # The new copy's bytes so far and the changes logged for replay.
  defp progress(repo) do
    sql =
      "SELECT (SELECT coalesce(sum(pg_total_relation_size(c.oid)), 0)::bigint FROM pg_class c " <>
        "JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'repack' " <>
        "AND c.relkind = 'r' AND c.relname LIKE 'table\\_%'), " <>
        "(SELECT coalesce(sum(n_live_tup), 0)::bigint FROM pg_stat_all_tables " <>
        "WHERE schemaname = 'repack' AND relname LIKE 'log\\_%')"

    case timed(repo, sql, @stmt_ms) do
      {:ok, %{rows: [[bytes, logged]]}} -> "new_table_bytes=#{bytes} log_rows=#{logged}"
      _ -> "new_table_bytes=unknown"
    end
  end

  # SIGINT: the client's handler cleans up its trigger and tables. Then wait
  # for it; a client that does not exit in 60 s is killed and the recovery
  # that follows cleans up instead.
  defp interrupt(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        _ = signal("INT", pid)

        receive do
          {^port, {:exit_status, _}} -> :ok
        after
          60_000 -> signal("KILL", pid)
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
  # against the OS trust store, any other TLS is require.
  @doc false
  def pg_env(config) do
    ssl =
      case config[:ssl] do
        opts when is_list(opts) ->
          if opts[:verify] == :verify_peer,
            do: [
              {"PGSSLMODE", "verify-full"},
              {"PGSSLROOTCERT", "/etc/ssl/certs/ca-certificates.crt"}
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

  # pg_repack's error lines can carry a DETAIL with key values; keep the
  # sentence, drop the detail.
  defp scrub(line), do: line |> String.split("DETAIL") |> hd() |> String.slice(0, 300)

  defp relfilenode(repo) do
    %{rows: [[n]]} =
      repo.query!("SELECT relfilenode FROM pg_class WHERE oid = 'public.notes'::regclass")

    n
  end

  defp toast_bytes(repo) do
    %{rows: [[n]]} =
      repo.query!(
        "SELECT coalesce(pg_total_relation_size(reltoastrelid), 0) FROM pg_class " <>
          "WHERE oid = 'public.notes'::regclass"
      )

    n
  end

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

  defp safe({:low_disk, free, need}), do: "low_disk free_bytes=#{free} need_bytes=#{need}"
  defp safe({:low_disk_during_run, {:ok, free}}), do: "low_disk_during_run free_bytes=#{free}"
  defp safe({:version_mismatch, rows, _exe}), do: "version_mismatch server=#{inspect(rows)}"
  defp safe({tag, detail}) when is_atom(tag) and is_binary(detail), do: "#{tag} #{detail}"
  defp safe(reason), do: Metadata.safe_reason(reason)

  defp log(level, msg) do
    Logger.log(
      level,
      "#{@name} #{msg}",
      Metadata.with_category(level, :boot, migration: @name, version: @version)
    )
  end

  defp now, do: System.monotonic_time(:millisecond)
end
