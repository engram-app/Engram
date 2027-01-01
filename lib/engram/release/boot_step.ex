defmodule Engram.Release.BootStep do
  @moduledoc """
  The owner-run boot steps `Engram.Release.migrate/0` runs after the
  migrations, on the migrator connection and inside the migration lock
  (release K's `Engram.Release.FolderHashDrop`, release L's
  `Engram.Release.NotesPathExpand`, release P's
  `Engram.Release.NotesPathContract`; the list is `Engram.Release.boot_steps/0`).
  The shared shape lives here once:

    * a completion ledger per step (`Engram.DataMigrations`): a done step
      costs one read and runs nothing;
    * a kill switch per step, a flags-only boolean key, read from the flags
      source ONCE per boot for all steps (`Engram.ServiceConfig.Flags.read_once/2`,
      3 s budget: the reader has not started in the migrate eval), and only
      when some step is pending. Absent means the step's `default` (on unless
      the step says otherwise). Each pending step logs `<step> flags read
      source=<appconfig|file|none> value=<true|false|absent>` at info in the
      `:boot` category, which ships to Loki, so prod can prove the switch was
      read. An unreadable source is a warning and the default applies;
    * one pinned session per step holding a session advisory lock on the
      step's name (`pg_try_advisory_lock`): a step another session holds (an
      orphaned build of a killed task still running) is skipped this boot;
    * ONE time budget for all steps of a boot (#{15_000} ms by default): each
      statement's `statement_timeout` is what is left of it (at most
      #{15_000} ms), and a step that starts with under #{1_000} ms left defers
      without running. The migration lock serializes a deploy's tasks and a
      step that keeps deferring is redone by each, so the last of three waits
      for both others: 3 x `worst_case_ms/0` (about 69 s) must fit the ECS
      web health-check grace (120 s);
    * lock waits: ALTER TABLE statements (which queue writers behind them)
      run under a 5 s `lock_timeout`; CONCURRENTLY statements (which block no
      DML, and whose waits for older transactions are lock waits) run with no
      `lock_timeout`, bounded by the budget alone;
    * never fails boot: an error, a timeout, a raise or an exit is a
      `<step> deferred` warning, the ledger row stays open and the next boot
      retries. Each step is idempotent, so a rerun from any point is safe.
  """

  alias Engram.DataMigrations
  alias Engram.Logger.Metadata
  alias Engram.Repo.Maintenance
  alias Engram.ServiceConfig.Flags

  require Logger

  @enforce_keys [:name, :version, :flag, :apply]
  defstruct @enforce_keys ++ [default: true, on_unreadable: nil]

  @typedoc """
  `apply` runs the step in its session (`t:session/0`): `:ok` (done, the
  ledger closes) or `{:defer, reason}` (left for the next boot). It may
  raise. `default` is the kill switch's value when the flag is absent.
  """
  @type t :: %__MODULE__{
          name: String.t(),
          version: pos_integer(),
          flag: atom(),
          apply: (session() -> :ok | {:defer, term()}),
          default: boolean(),
          on_unreadable: boolean() | nil
        }

  @typedoc """
  A step's pinned connection and the boot's deadline (monotonic ms).
  `max_statement_ms` raises the per-statement cap for work run by hand.
  """
  @type session :: %{
          required(:repo) => module(),
          required(:deadline) => integer(),
          optional(:max_statement_ms) => pos_integer()
        }

  @type result :: :skipped | :disabled | :done | :deferred | :busy

  @flags_timeout_ms 3_000
  # LockTimeoutRetry's value (priv/repo/migrations/lock_timeout_retry.exs).
  @lock_timeout "5s"
  @budget_ms 15_000
  @max_statement_ms 15_000
  @min_statement_ms 1_000
  # A failed build's INVALID leftover is dropped even with the budget spent:
  # an invalid UNIQUE index still enforces uniqueness on writes.
  @cleanup_ms 5_000

  @doc """
  A bound on one task's boot-step time: the budget and one cleanup drop
  past it (20 s), plus the flags read counted again (it runs inside the
  budget, so a slow source takes its time from the steps; adding it keeps
  the bound conservative). The migration lock serializes a deploy's tasks,
  so the last of three can wait for two others before its own. Accepted
  slack: each statement's client timeout is 5 s past its server
  `statement_timeout`, so a Postgres that ignored the latter could run one
  statement 5 s over.
  """
  # No @spec: dialyzer's :underspecs flags `pos_integer()` against the literal.
  def worst_case_ms, do: @flags_timeout_ms + @budget_ms + @cleanup_ms

  @doc """
  Runs `steps` in order on `repo` (a migrator-credential repo) and returns
  `[{name, result}]`. One step's failure never stops the next. Never raises.
  `opts`: `:flags_timeout_ms`, `:budget_ms` (all steps together).
  """
  @spec run_all(module(), [t()], keyword()) :: [{String.t(), result()}]
  def run_all(repo, steps, opts \\ []) do
    timeout = Keyword.get(opts, :flags_timeout_ms, @flags_timeout_ms)
    deadline = now() + Keyword.get(opts, :budget_ms, @budget_ms)

    {results, _flags} =
      Enum.map_reduce(steps, :unread, fn step, flags ->
        {result, flags} = run_one(repo, step, flags, timeout, deadline)
        {{step.name, result}, flags}
      end)

    results
  end

  defp run_one(repo, step, flags, timeout, deadline) do
    if DataMigrations.done?(step.name, step.version) do
      {:skipped, flags}
    else
      flags = if flags == :unread, do: read_flags(timeout), else: flags

      result =
        cond do
          not enabled?(step, flags) -> :disabled
          deadline - now() < @min_statement_ms -> deferred(step, :boot_budget_spent)
          true -> apply_step(repo, step, deadline)
        end

      {result, flags}
    end
  rescue
    e -> {deferred(step, e), flags}
  catch
    kind, reason -> {deferred(step, {kind, reason}), flags}
  end

  # Each outcome line carries the step's elapsed time, so a build creeping
  # toward the budget shows in Loki before it starts deferring every boot.
  defp apply_step(repo, step, deadline) do
    started = now()

    case in_session(repo, step.name, %{repo: repo, deadline: deadline}, step.apply) do
      :ok ->
        :ok = DataMigrations.mark_done(step.name, step.version)

        Logger.info(
          "#{step.name} done elapsed_ms=#{now() - started}",
          Metadata.with_category(:info, :boot, migration: step.name, version: step.version)
        )

        :done

      :busy ->
        Logger.info(
          "#{step.name} held by another session; the next boot retries elapsed_ms=#{now() - started}",
          Metadata.with_category(:info, :boot, migration: step.name)
        )

        :busy

      {:defer, reason} ->
        deferred(step, reason, now() - started)
    end
  end

  # One pinned connection: the advisory lock, then the session's lock and
  # statement bounds, reset afterwards. No checkout deadline: each statement
  # carries its own bound, and DBConnection's default would cover the block.
  @doc """
  Runs `fun` on one pinned connection of `repo`, under the session advisory
  lock of `name` and the 5 s `lock_timeout`. `:busy` when the lock is held.
  """
  @spec in_session(module(), String.t(), session(), (session() -> out)) :: out | :busy
        when out: var
  def in_session(repo, name, session, fun) do
    repo.checkout(
      fn ->
        key = lock_key(name)

        case repo.query!("SELECT pg_try_advisory_lock($1)", [key], log: false) do
          %{rows: [[true]]} ->
            repo.query!("SET lock_timeout = '#{@lock_timeout}'")

            try do
              fun.(session)
            after
              repo.query!("RESET lock_timeout")
              repo.query!("RESET statement_timeout")
              repo.query!("SELECT pg_advisory_unlock($1)", [key], log: false)
            end

          _ ->
            :busy
        end
      end,
      timeout: :infinity
    )
  end

  @doc "The session advisory lock key of the step `name` (int4 range)."
  @spec lock_key(String.t()) :: integer()
  def lock_key(name), do: :erlang.phash2({__MODULE__, name}, 2_147_483_647)

  @doc """
  One read of the flags source outside the reader (an eval starts none):
  `{:ok, source_label, flags}`, `:none` (no source configured) or
  `{:error, source_label, reason}`. Never raises. Also used by
  `Engram.Release.NotesRepack`.
  """
  # No @spec: dialyzer's :underspecs flags the literal labels.
  def read_flags(timeout_ms \\ @flags_timeout_ms) do
    case Application.get_env(:engram, :service_flags) do
      nil ->
        :none

      source ->
        # The migrate eval starts no app. The fetch needs Req (and its Finch
        # pool, which ex_aws's Req client shares) and ex_aws, whose AuthCache
        # holds the task-role credentials that sign the AppConfig call.
        _ = Application.ensure_all_started([:req, :ex_aws])

        case Flags.read_once(source, timeout_ms) do
          {:ok, flags} -> {:ok, source_label(source), flags}
          {:error, reason} -> {:error, source_label(source), reason}
        end
    end
  rescue
    e -> {:error, "unknown", e}
  catch
    kind, reason -> {:error, "unknown", {kind, reason}}
  end

  defp source_label({:appconfig, _}), do: "appconfig"
  defp source_label({:file, _}), do: "file"

  defp enabled?(step, :none), do: flags_read(step, "none", :absent)

  defp enabled?(step, {:ok, source, flags}),
    do: flags_read(step, source, Map.get(flags, step.flag, :absent))

  defp enabled?(step, {:error, _source, reason}) do
    # A step that cannot be undone by the next boot sets `on_unreadable: false`.
    run? = if is_nil(step.on_unreadable), do: step.default, else: step.on_unreadable

    Logger.warning(
      "#{step.name} flags unreadable; running with the default (#{on_off(run?)})",
      Metadata.with_category(:warning, :boot, migration: step.name, reason: safe(reason))
    )

    run?
  end

  # The positive proof the kill switch was read. Values are a boolean or
  # absent (the flags parser validates the type), so nothing logged is secret.
  defp flags_read(step, source, value) do
    Logger.info(
      "#{step.name} flags read source=#{source} value=#{value}",
      Metadata.with_category(:info, :boot, migration: step.name)
    )

    if value == :absent, do: step.default, else: value
  end

  defp on_off(true), do: "on"
  defp on_off(false), do: "off"

  @doc """
  Runs `statements` in order in the session; the first error stops the rest
  and comes back as `{:defer, error}`. `opts` as `query/4`.
  """
  @spec exec(session(), [String.t()], keyword()) :: :ok | {:defer, term()}
  def exec(session, statements, opts \\ []) do
    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case query(session, sql, [], opts) do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, {:defer, e}}
      end
    end)
  end

  @doc """
  One statement under the session's bounds: `statement_timeout` is what is
  left of the boot budget (at most #{@max_statement_ms} ms); under
  #{@min_statement_ms} ms left it is not sent (`{:error, :boot_budget_spent}`).
  A CONCURRENTLY statement runs with no `lock_timeout` (it blocks no DML,
  and its waits for older transactions are lock waits a 5 s bound would turn
  into chronic deferrals); `cleanup: true` bounds it by #{@cleanup_ms} ms
  instead of the budget.
  """
  @spec query(session(), String.t(), list(), keyword()) :: {:ok, term()} | {:error, term()}
  def query(%{repo: repo} = session, sql, params \\ [], opts \\ []) do
    left = if Keyword.get(opts, :cleanup, false), do: @cleanup_ms, else: statement_ms(session)

    if left < @min_statement_ms do
      {:error, :boot_budget_spent}
    else
      concurrent = Regex.match?(~r/\bCONCURRENTLY\b/i, sql)
      repo.query!("SET statement_timeout = #{left}")
      if concurrent, do: repo.query!("SET lock_timeout = 0")

      try do
        repo.query(sql, params, timeout: left + 5_000)
      after
        if concurrent, do: repo.query!("SET lock_timeout = '#{@lock_timeout}'")
      end
    end
  end

  # Whether the login reads every row of a table: row security does not apply
  # to it (a superuser, BYPASSRLS), or a policy of its own lets every row
  # through (`maintenance_all`). 0 in `polroles` is PUBLIC.
  @sees_every_row """
  SELECT NOT row_security_active($1::text::regclass) OR EXISTS (
    SELECT 1 FROM pg_policy p CROSS JOIN LATERAL unnest(p.polroles) AS r(role)
    WHERE p.polrelid = $1::text::regclass AND p.polpermissive AND p.polcmd IN ('*', 'r')
      AND pg_get_expr(p.polqual, p.polrelid) = 'true'
      AND CASE WHEN r.role = 0 THEN true ELSE pg_has_role(r.role, 'USAGE') END)
  """

  @doc """
  Runs `fun.(repo)` over every tenant's rows of `table`, in one transaction
  bounded by what is left of the boot budget: `{:ok, result}` or `{:error, e}`
  (a raise included; under #{@min_statement_ms} ms left, `:boot_budget_spent`).
  The migrator owns the tenant tables but is not a superuser, so FORCE RLS
  filters every row it reads or writes: in prod a statement on its session
  sees nothing. The maintenance credential's `maintenance_all` policies
  see every tenant, so `fun` runs there when it is configured (SaaS), on a
  one-connection pool opened for it (the eval starts no app). Without it
  (self-host, whose migrator is usually a superuser) it runs on the migrator
  session.

  Either login may still be filtered (a self-host on a managed Postgres, a
  maintenance URL with the wrong role). Then a count reads 0 whatever is
  there, and a drop guarded by it would run. So `fun` runs only for a login
  proven to read every row of `table`; otherwise `{:error, :rls_hides_rows}`
  and an error line that says what to set.
  """
  @spec cross_tenant(session(), String.t(), (module() -> term())) ::
          {:ok, term()} | {:error, term()}
  def cross_tenant(%{repo: repo} = session, table, fun) do
    left = statement_ms(session)

    cond do
      left < @min_statement_ms ->
        {:error, :boot_budget_spent}

      Application.get_env(:engram, :maintenance_repo_enabled, false) ->
        with_maintenance(fn ->
          Maintenance.transaction(
            fn ->
              _ = Maintenance.query!("SET LOCAL statement_timeout = #{left}")
              if_unfiltered(Maintenance, table, fun)
            end,
            timeout: left + 5_000
          )
        end)
        |> unfiltered(table)

      true ->
        repo.transaction(
          fn ->
            _ = repo.query!("SET LOCAL statement_timeout = #{left}")
            if_unfiltered(repo, table, fun)
          end,
          timeout: left + 5_000
        )
        |> unfiltered(table)
    end
  rescue
    e -> {:error, e}
  end

  defp if_unfiltered(repo, table, fun) do
    case repo.query!(@sees_every_row, ["public." <> table], log: false) do
      %{rows: [[true]]} -> {:ran, fun.(repo)}
      _ -> :rls_hides_rows
    end
  end

  defp unfiltered({:ok, {:ran, result}}, _table), do: {:ok, result}

  defp unfiltered({:ok, :rls_hides_rows}, table) do
    Logger.error(
      "row security hides rows of #{table} from the login the boot steps read with; set " <>
        "MAINTENANCE_DATABASE_URL to the engram_maintenance role, or MIGRATOR_DATABASE_URL " <>
        "to a superuser",
      Metadata.with_category(:error, :boot, [])
    )

    {:error, :rls_hides_rows}
  end

  defp unfiltered({:error, _} = error, _table), do: error

  # The running pool when there is one (a node, a test); else one connection
  # from the pool's config, for this call only, stopped after it.
  defp with_maintenance(fun) do
    case Process.whereis(Maintenance) do
      nil ->
        {:ok, pid} = Maintenance.start_link(name: nil, pool_size: 1)

        try do
          _ = Maintenance.put_dynamic_repo(pid)
          fun.()
        after
          _ = Maintenance.put_dynamic_repo(Maintenance)
          Supervisor.stop(pid)
        end

      _pid ->
        fun.()
    end
  end

  @exclusive_attempts 3
  @exclusive_backoff_ms 250

  @doc """
  One statement that takes ACCESS EXCLUSIVE on a table other sessions use
  (a column drop, a table drop): `query/4` under the session's 5 s
  `lock_timeout`, a lock timeout retried up to #{@exclusive_attempts}
  attempts with a growing pause, inside the boot budget (`query/4` refuses
  a statement once it is spent). Each failed wait is a warning
  `<step> <what> lock timeout attempt=<n>; retrying`. Any other error, or
  the last timeout, is `{:defer, error}`: the ledger stays open and the next
  boot retries.
  """
  @spec exclusive(session(), String.t(), String.t(), String.t(), pos_integer()) ::
          :ok | {:defer, term()}
  def exclusive(session, sql, step, what, attempt \\ 1) do
    case query(session, sql) do
      {:ok, _} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}}
      when attempt < @exclusive_attempts ->
        Logger.warning(
          "#{step} #{what} lock timeout attempt=#{attempt}; retrying",
          Metadata.with_category(:warning, :boot, migration: step)
        )

        Process.sleep(@exclusive_backoff_ms * attempt)
        exclusive(session, sql, step, what, attempt + 1)

      {:error, e} ->
        {:defer, e}
    end
  end

  @doc """
  The `statement_timeout` a statement of `session` gets: what is left of the
  boot budget, at most #{@max_statement_ms} ms.
  """
  @spec statement_ms(session()) :: number()
  def statement_ms(session),
    do: min(session.deadline - now(), Map.get(session, :max_statement_ms, @max_statement_ms))

  @doc """
  `:valid`, `:invalid` (a failed or killed CONCURRENTLY build: never done)
  or `:absent`, for the index `name` in the public schema.
  """
  @spec index_state(session(), String.t()) :: :valid | :invalid | :absent
  def index_state(%{repo: repo}, name) do
    %{rows: rows} =
      repo.query!(
        "SELECT i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid " <>
          "JOIN pg_namespace n ON n.oid = c.relnamespace " <>
          "WHERE c.relname = $1 AND n.nspname = 'public'",
        [name],
        log: false
      )

    case rows do
      [[true]] -> :valid
      [[false]] -> :invalid
      [] -> :absent
    end
  end

  @doc """
  Builds the index `name` (`create` is its `CREATE [UNIQUE] INDEX
  CONCURRENTLY IF NOT EXISTS` statement): a valid one is done; an INVALID
  one is dropped first; after the build it must read valid. A failed or
  timed-out build's INVALID leftover is dropped at once (an invalid UNIQUE
  index still enforces uniqueness on writes); if that drop fails too, the
  next attempt drops it before building.
  """
  @spec build_index(session(), String.t(), String.t()) :: :ok | {:defer, term()}
  def build_index(session, name, create) do
    case index_state(session, name) do
      :valid ->
        :ok

      state ->
        drop = "DROP INDEX CONCURRENTLY IF EXISTS #{name}"
        pre = if state == :invalid, do: [drop], else: []

        with :ok <- exec(session, pre),
             :ok <- built(session, name, exec(session, [create])) do
          :ok
        else
          {:defer, _} = defer ->
            _ =
              if index_state(session, name) == :invalid,
                do: exec(session, [drop], cleanup: true)

            defer
        end
    end
  end

  defp built(session, name, :ok) do
    if index_state(session, name) == :valid,
      do: :ok,
      else: {:defer, :index_invalid_after_build}
  end

  defp built(_session, _name, defer), do: defer

  defp deferred(step, reason, elapsed_ms \\ 0) do
    Logger.warning(
      "#{step.name} deferred; the next boot retries elapsed_ms=#{elapsed_ms}",
      Metadata.with_category(:warning, :boot, migration: step.name, reason: safe(reason))
    )

    _ = open_ledger(step)
    :deferred
  end

  # Best effort: a ledger write failing too must not fail boot.
  defp open_ledger(step) do
    DataMigrations.note_open(step.name, step.version)
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  @doc """
  The `@statements` literals of the migration at `file` (a path under the
  app's priv, e.g. `"priv/repo/migrations/<v>_<name>_drops.exs"`), read by
  parsing the file, never by evaluating it: loading a migration runs code
  (sobelow RCE.Compile) and re-requires its helper `lock_timeout_retry.exs`,
  which the migrator has already compiled ("redefining module"). The
  migration stays the one source of a drop's DDL, where the migration-gates
  contract-references check reads it. The caller passes a literal suffix, so
  nothing outside the release picks the file. Pinned in .sobelow-skips
  (Traversal.FileModule). Raises unless the file holds exactly one
  `@statements` list of string literals.
  """
  @spec migration_statements(String.t()) :: [String.t(), ...]
  def migration_statements(file) do
    path = Application.app_dir(:engram, file)

    {_, found} =
      path
      |> File.read!()
      |> Code.string_to_quoted!(file: path)
      |> Macro.prewalk([], fn
        {:@, _, [{:statements, _, [list]}]} = node, acc when is_list(list) -> {node, [list | acc]}
        node, acc -> {node, acc}
      end)

    case found do
      [[_ | _] = sqls] -> if Enum.all?(sqls, &is_binary/1), do: sqls, else: bad(path)
      _ -> bad(path)
    end
  end

  @spec bad(Path.t()) :: no_return()
  defp bad(path), do: raise("#{path}: expected one @statements list of string literals")

  # A hot table's stall bound (see `short_lock_wait/2`).
  @short_lock_timeout "1s"

  @doc """
  Runs `fun` with the session's `lock_timeout` at #{@short_lock_timeout}
  instead of #{@lock_timeout}, then back. For a statement whose lock WAIT
  stalls a hot table: an FK drop takes ACCESS EXCLUSIVE on the referenced
  table (Postgres removes its RI triggers), and while it waits every read
  and write of that table queues behind it. `exclusive/5` inside still
  retries a timeout, so a busy table costs a deferral, not an outage.
  """
  @spec short_lock_wait(session(), (-> result)) :: result when result: var
  def short_lock_wait(%{repo: repo}, fun) do
    repo.query!("SET lock_timeout = '#{@short_lock_timeout}'")

    try do
      fun.()
    after
      repo.query!("SET lock_timeout = '#{@lock_timeout}'")
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp safe(%{__exception__: true} = e), do: Metadata.safe_reason(e)
  defp safe(reason) when is_atom(reason) or is_binary(reason), do: to_string(reason)
  defp safe(reason), do: Metadata.safe_exit_reason(reason)
end
