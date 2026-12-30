defmodule Engram.Repo do
  use Ecto.Repo,
    otp_app: :engram,
    adapter: Ecto.Adapters.Postgres

  alias Engram.Logger.Metadata

  require Logger

  # MUST stay in lockstep with the set of tables that have ROW LEVEL SECURITY
  # enabled in the schema. `tenant_table_guard_test` asserts this list equals
  # the live RLS set so the two can't drift. onboarding_actions and
  # crdt_update_log were added 2026-06-29: the audit found them RLS-on in the
  # DB but absent here, so the prepare_query tripwire wasn't covering them
  # (Engram#788). Their access is already correct — onboarding_actions via
  # `skip_tenant_check`, crdt_update_log via `with_tenant` — so listing them
  # only tightens the guard, it doesn't change behavior. `chunks` left the
  # list in release R5, which drops it (`Engram.Release.ChunksContract`): a
  # listed table that is gone reads as RLS inactive to `TenancyGuard`.
  @tenant_tables ~w(notes attachments api_keys vaults user_agreements onboarding_actions crdt_update_log note_links vault_index_states vault_index_update_log account_exports note_revisions subscriptions note_bodies note_attrs frontmatter_keys embedding_cache chunk_points rebuild_manifest rebuild_manifest_vaults attachment_uploads note_index_state folders name_terms keyword_feed keyword_deletions crdt_lineage_archive upload_links attachment_download_copies attachment_reseals dek_rotation_progress plugin_refusals security_events)a

  @doc """
  The tables guarded by `prepare_query/3`, which must equal the set of tables
  with ROW LEVEL SECURITY enabled in the schema. Exposed for the drift test.

  No `@spec`: the body is a compile-time-constant list, so any `[atom()]` spec
  is a dialyzer `contract_supertype` of the inferred literal type.
  """
  def tenant_tables, do: @tenant_tables

  @doc """
  The repo to use for work that legitimately spans tenants.

  Returns `Engram.Repo.Maintenance` where a second credential is configured,
  and `__MODULE__` otherwise — so a caller reads the same either way and
  self-host needs no second connection. See `Engram.Repo.Maintenance` for which
  deployment wants which, and `Engram.Repo.TenancyGuard` for what notices when
  the answer is wrong.

  Resolved per call rather than at compile time: `MAINTENANCE_DATABASE_URL` is
  read in `config/runtime.exs`, which runs after this module is built.

  No `@spec`, for the same reason `tenant_tables/0` above carries none: the
  body returns one of two literal module atoms, so `module()` is a dialyzer
  `contract_supertype` of the inferred `Engram.Repo | Engram.Repo.Maintenance`.
  """
  def maintenance do
    if Application.get_env(:engram, :maintenance_repo_enabled, false) do
      Engram.Repo.Maintenance
    else
      __MODULE__
    end
  end

  @doc """
  `true` when a cross-tenant sweep would read blind: RLS is enforced and no
  maintenance pool is configured, so `maintenance/0` is this repo and every
  tenant-table read comes back filtered to zero rows. A sweep that deletes on
  absence ("no row references this") must refuse rather than act on that.
  """
  @spec tenancy_unsafe?() :: boolean()
  def tenancy_unsafe?, do: maintenance() == __MODULE__ and Engram.Repo.TenancyGuard.enforced?()

  @doc """
  Runs `fun` unless `tenancy_unsafe?/0`. Then logs `"<name> refusing to run:
  <why>"` at :error and returns `{:error, :tenancy_unsafe}` without running
  it: the one refusal every cross-tenant sweep makes rather than act on a
  blind read. Pair with `max_attempts: 1` so it discards instead of retrying.
  """
  @spec maintenance_only(String.t(), String.t(), (-> result)) ::
          result | {:error, :tenancy_unsafe}
        when result: term()
  def maintenance_only(name, why, fun) do
    if tenancy_unsafe?() do
      Logger.error("#{name} refusing to run: #{why}", Metadata.with_category(:error, :oban, []))
      {:error, :tenancy_unsafe}
    else
      fun.()
    end
  end

  @doc """
  Take a transaction-scoped Postgres advisory lock keyed on a string id (a
  note/attachment/source-note UUID, etc). Released automatically at
  commit/rollback — the caller must already be inside a transaction (e.g.
  `with_tenant/2`) or the lock releases the instant this call returns.

  `hashtextextended(id, 0)` maps the string to the bigint advisory-lock
  keyspace. This is the ONE place that formula lives — any two callers that
  need to serialize on the SAME logical id must both call this, not
  reimplement the query, because the correctness of such a pair rests
  entirely on both sides hashing to an IDENTICAL key. Collisions across
  UNRELATED ids are tolerable (an unrelated write waits, a latency cost, not
  a correctness issue).

  Current callers: `Engram.Links.lock_source_note!/1`, serializing concurrent
  link-extraction writes for the same source note, and
  `Engram.Vaults.lock_folder_writes!/1` (its `try` side is
  `try_advisory_locks/2`). The CRDT genesis-seed lock
  this was originally added for (#1409) was removed in round 4 — a
  post-commit room eviction replaced it, so genesis seeding no longer takes
  this lock.
  """
  @spec advisory_lock!(String.t()) :: :ok
  def advisory_lock!(id) when is_binary(id) do
    _ = query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [id])
    :ok
  end

  @doc """
  `advisory_lock!/1`'s lock on every one of `ids`, without waiting, on `repo`
  (this one, or a maintenance repo) in the caller's transaction: true when
  all were free (and are now held to the end of the transaction). The same
  key formula as `advisory_lock!/1`, so a `try` and a `lock` on one id meet.
  """
  @spec try_advisory_locks(module(), [String.t()]) :: boolean()
  def try_advisory_locks(repo, ids) when is_list(ids) do
    %{rows: [[free?]]} =
      repo.query!(
        "SELECT coalesce(bool_and(pg_try_advisory_xact_lock(hashtextextended(k, 0))), true) " <>
          "FROM unnest($1::text[]) AS k",
        [ids]
      )

    free?
  end

  @doc """
  Executes `fun` inside a transaction with RLS tenant context set.

  Sets both the process-dict guard (for prepare_query) and the
  PostgreSQL transaction-local `app.current_tenant` (for RLS enforcement).

  `tenant_id` is a canonical UUID string (post PG18+UUIDv7 rework).
  The RLS policy compares `user_id = NULLIF(current_setting('app.current_tenant'), '')::uuid`
  (cast once per statement), so the bind value must be a UUID string; '' means
  no tenant.

  Wire shape: tenant + role drop are applied in ONE parameterized
  `SELECT set_config(...)` (`set_config(..., true)` is exactly SET LOCAL).
  A top-level block costs three round trips: BEGIN, `tenant_enter`, COMMIT.
  Both settings are transaction-scoped, so COMMIT or ROLLBACK resets them and
  the pooled connection goes back clean (pinned on a real pool by
  `Engram.Repo.TenantTxnCommitResetTest`). A block nested in a plain
  `Repo.transaction/1` issues no BEGIN, COMMIT or SAVEPOINT: it joins the
  outer transaction and costs two, `tenant_enter` and `tenant_exit`, the
  reset clearing both before the outer transaction carries on (#1761).

  Re-entrant: a nested call for the SAME tenant inside an active
  with_tenant transaction runs `fun` directly (the settings are
  transaction-scoped and still in force) and returns `{:ok, result}` for
  shape-compatibility with the transactional path. A nested call for a
  DIFFERENT tenant raises — silently switching RLS identity
  mid-transaction is never legitimate.

  A re-entrant call opens NO savepoint, and neither does a plain
  `Repo.transaction/1` nested inside one. So `Repo.rollback/1` inside a nested
  block does not return `{:error, _}` to that block's caller: it unwinds to the
  OUTERMOST transaction and rolls the whole thing back (an MCP tool call is one
  outer transaction). A failed statement poisons the outer transaction the same
  way. Code that can run nested reports a refusal by returning `{:error, _}`,
  not by rolling back, and must not write before deciding to refuse.
  """
  def with_tenant(tenant_id, fun) when is_binary(tenant_id) do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, uuid} ->
        case Process.get(:engram_tenant) do
          ^uuid ->
            if in_transaction?() do
              {:ok, fun.()}
            else
              run_with_tenant(uuid, fun)
            end

          nil ->
            run_with_tenant(uuid, fun)

          other ->
            raise ArgumentError,
                  "with_tenant nested for a different tenant " <>
                    "(active: #{other}, requested: #{uuid})"
        end

      :error ->
        raise ArgumentError,
              "tenant_id must be a canonical UUID string, got: #{inspect(tenant_id)}"
    end
  end

  def with_tenant(tenant_id, _fun) do
    raise ArgumentError,
          "tenant_id must be a canonical UUID string, got: #{inspect(tenant_id)}"
  end

  @doc """
  `with_tenant/2` returning the bare result instead of `{:ok, result}`.

  The transactional path returns `{:ok, result}` and the re-entrant path is
  shaped to match it, so `{:ok, _} = Repo.with_tenant(...)` appears at 11 call
  sites purely to unwrap something that cannot legitimately be anything else:
  the transaction only fails via `rollback/1`, which nothing inside a
  `with_tenant` block calls.

  Use this where the tuple carries no information. Keep `with_tenant/2` where
  a caller genuinely branches on the result.
  """
  def with_tenant!(tenant_id, fun) do
    {:ok, result} = with_tenant(tenant_id, fun)
    result
  end

  @doc """
  `with_tenant!/2` for a READER that must see one snapshot: every statement
  of `fun` reads the same committed state, so a concurrent commit (a drift
  heal, a folder rename) cannot land between two of them and make the reader
  see a row in neither, or in both.

  Top level (a real BEGIN on the app pool): the transaction opens with
  `SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY` before the
  tenant is entered, one more round trip (the `tenant_snapshot` statement).
  READ ONLY: a write inside raises, so only reads go here.

  Nested (`in_transaction?/0` true): the isolation of a transaction can only
  be set by its first statement, so `fun` runs inline in the caller's
  transaction and under its rules. The folder writes (`Engram.Folders`
  rename, batch move) take the vault's folder-write lock first
  (`Vaults.lock_folder_writes!/1`), which `DataMigrations.FolderTable`'s heal
  also takes, so no heal commits in between. The MCP request transaction
  nests the folder listings too: they stay correct at READ COMMITTED (one
  statement for the counts, drift read before rows, stale before placed).

  The test sandbox runs every transaction as a savepoint, so there `fun` runs
  at READ COMMITTED and read-write: READ ONLY is enforced in prod only, and a
  write added inside a snapshot block passes the suite and raises `25006` in
  prod (`Engram.Repo.SnapshotTest` covers the real top level).
  """
  @spec with_tenant_snapshot!(Ecto.UUID.t(), (-> result)) :: result when result: term()
  def with_tenant_snapshot!(tenant_id, fun) do
    if in_transaction?() do
      with_tenant!(tenant_id, fun)
    else
      Process.put(:engram_tenant_snapshot, true)

      try do
        with_tenant!(tenant_id, fun)
      after
        Process.delete(:engram_tenant_snapshot)
      end
    end
  end

  # NOLOGIN roles a tenant-less DISCOVERY read switches to (#1867). Each one's
  # `*_discovery` SELECT policy is scoped TO it, so a plain engram_app query
  # with no tenant set never gets the discovery read. Created by
  # `Engram.Release.prepare_database/0`; engram_app holds each one
  # `WITH INHERIT FALSE, SET TRUE`.
  @discovery_roles [:engram_key_lookup, :engram_sub_lookup]
  @type discovery_role :: :engram_key_lookup | :engram_sub_lookup

  @doc """
  Runs `fun` as a discovery role (`engram_key_lookup` for API keys,
  `engram_sub_lookup` for subscriptions by Paddle id): in its own transaction,
  under `SET LOCAL ROLE`, with the tenant tripwire off (`cross_tenant/1`).
  The role in effect before is restored before the transaction ends, because
  `SET LOCAL` survives a savepoint release (see `run_with_tenant/2`), and a
  plain reset to `none` inside an enclosing `with_tenant/2` on a superuser
  connection would leave the rest of that block unenforced.

  Only for a read whose owner is the thing being looked up, so there is no
  tenant to scope by. Returns `fun`'s result. Owns the `after_commit/1`
  queue like `transaction_after_commit/1`: anything queued during the read
  runs once its transaction has ended and the connection is released.
  """
  @spec as_discovery_role(discovery_role(), (-> result)) :: result when result: term()
  def as_discovery_role(role, fun) when role in @discovery_roles and is_function(fun, 0) do
    {:ok, result} =
      transaction_after_commit(fn ->
        # MATERIALIZED: the previous role is read before the switch.
        %{rows: [[previous, _]]} =
          query!(
            "WITH prev AS MATERIALIZED (SELECT current_setting('role') AS r) " <>
              "SELECT r, set_config('role', $1, true) FROM prev",
            [Atom.to_string(role)],
            source: "discovery_role_enter"
          )

        result = cross_tenant(fun)

        _ =
          query!("SELECT set_config('role', $1, true)", [previous], source: "discovery_role_exit")

        result
      end)

    result
  end

  @doc """
  Runs `fun` with the tenant tripwire suspended, for queries that legitimately
  span tenants.

  This is the replacement for `skip_tenant_check: true`, and the difference is
  entirely one of legibility: the option sits at the end of a single query,
  often many lines from the `from(...)` it belongs to, and reads as a local
  detail. A block names the intent, covers every query inside it, and is
  visible in a diff.

  Neither one is a scope. Both suppress only `prepare_query/3`, an
  application-level guard; neither sets any Postgres session state. Where RLS
  is enforced, the queries inside this block are still filtered by the tenant
  policy unless the connecting role is exempt from it. That is what
  `Engram.Repo.Maintenance` is for, and when a call site needs the real thing
  it should run through `maintenance()`.

  Emits the same `:tenant_check_skipped` telemetry the keyword does, so the
  existing metric keeps counting the same population across the migration.

  Re-entrant: it restores the PREVIOUS flag value rather than clearing it, so
  a nested call cannot re-arm the tripwire for the remainder of an enclosing
  block. (An earlier version of this docstring called that "not re-entrant-safe
  by design", which inverts the conclusion — restoring the previous value is
  precisely what makes nesting safe.)

  The flag is process-local, so it does NOT propagate to a process spawned
  inside the block: a `Task.async_stream` or an `Engram.TaskSupervisor` fan-out
  started in here fails CLOSED with `Engram.TenantError` from the child, far
  from this call. That polarity is correct — a child that silently inherited a
  bypass is the worse failure — but it is surprising, so wrap the work inside
  the child rather than around the spawn.
  """
  def cross_tenant(fun) when is_function(fun, 0) do
    previous = Process.get(:engram_cross_tenant, false)
    Process.put(:engram_cross_tenant, true)

    try do
      fun.()
    after
      Process.put(:engram_cross_tenant, previous)
    end
  end

  @doc """
  Runs `fun` with both sort methods off (`enable_sort`,
  `enable_incremental_sort`, transaction-local) on `repo`, and returns its
  result. A keyset page whose ORDER BY one index yields then has one plan
  shape: Postgres 18 ranks plans by their count of disabled nodes before
  cost, so no statistics can swap the ordered walk for a scan plus a Sort
  (which reads every row after the cursor). Run the query unnamed
  (`prepare: :unnamed`) so it is planned under these settings.

  Joins the caller's transaction (a `with_tenant/2` block) or opens one,
  and puts the previous values back after `fun`, so no later statement of
  an enclosing transaction plans with sorts off. (Not a rollback: Ecto
  flattens nested transactions, so an inner rollback aborts the caller's.)
  If `fun` raises, the transaction is aborted and the settings go with it.
  """
  @spec index_order_only(module(), (-> result)) :: result when result: term()
  def index_order_only(repo \\ __MODULE__, fun) when is_function(fun, 0) do
    set =
      "SELECT set_config('enable_sort', $1, true), set_config('enable_incremental_sort', $2, true)"

    {:ok, result} =
      repo.transaction(fn ->
        %{rows: [[sort, incremental]]} =
          repo.query!(
            "SELECT current_setting('enable_sort'), current_setting('enable_incremental_sort')"
          )

        repo.query!(set, ["off", "off"])
        result = fun.()
        repo.query!(set, [sort, incremental])
        result
      end)

    result
  end

  @doc """
  Runs `fun` under a savepoint of the open transaction and returns its
  result. If it raises, only its own statements (and any `set_config(..., true)`
  it made) are undone and the error is re-raised, so a caller that rescues it
  can go on with a transaction a failed statement would otherwise have
  aborted. A nested `transaction/1` cannot do this: Ecto flattens it, so an
  inner failure aborts the caller's.

  Needs an open transaction. A lost connection takes the whole transaction
  with it: the rollback here then raises too.
  """
  @spec savepoint((-> result)) :: result when result: term()
  def savepoint(fun) when is_function(fun, 0) do
    _ = query!("SAVEPOINT engram_block")

    try do
      result = fun.()
      _ = query!("RELEASE SAVEPOINT engram_block")
      result
    rescue
      e ->
        _ = query!("ROLLBACK TO SAVEPOINT engram_block")
        # ROLLBACK TO keeps the savepoint: left open, an enclosing block of
        # the same name would roll back to it, not to its own start.
        _ = query!("RELEASE SAVEPOINT engram_block")
        reraise e, __STACKTRACE__
    end
  end

  @doc """
  Runs `fun` once the outermost `with_tenant/2` transaction commits.

  Outside a tenant transaction it runs `fun` now. Inside one it queues `fun`;
  the queue is dropped if that transaction rolls back or raises. Use it for
  side effects other processes observe (broadcasts, room pushes, cache
  evictions): fired before commit, a peer can act on, or re-cache, a row that
  is not visible yet or never will be.

  The callbacks run after commit, so a raise in one is logged (category
  `:data`) and the rest still run: the write is durable, and failing the
  caller would report it as lost.

  Limit: a `with_tenant/2` nested in a plain `Repo.transaction` only joins that
  transaction, so its callbacks run when the block returns, before the real
  commit. Open such a transaction with `transaction_after_commit/1` instead.
  """
  @spec after_commit((-> any())) :: :ok
  def after_commit(fun) when is_function(fun, 0) do
    case Process.get(:engram_after_commit) do
      nil ->
        _ = fun.()
        :ok

      queue ->
        Process.put(:engram_after_commit, [fun | queue])
        :ok
    end
  end

  @doc """
  A plain `transaction/1` (no tenant) that owns the `after_commit/1` queue,
  for a caller composing several `with_tenant/2` legs atomically: the legs'
  callbacks run once THIS transaction commits, not when each leg returns.
  """
  @spec transaction_after_commit((-> any())) :: {:ok, any()} | {:error, any()}
  def transaction_after_commit(fun) when is_function(fun, 0),
    do: shed_on_bound(fn -> owning_after_commit(fn -> transaction(fun) end) end)

  defp run_with_tenant(uuid, fun),
    do: shed_on_bound(fn -> owning_after_commit(fn -> tenant_transaction(uuid, fun) end) end)

  # Only the outermost transaction owns the queue. Re-entrant with_tenant calls
  # never get here, so this is false only for one opened inside a queue owner.
  defp owning_after_commit(txn) do
    owner? = is_nil(Process.get(:engram_after_commit))

    if owner?, do: Process.put(:engram_after_commit, [])

    {result, callbacks} =
      try do
        {txn.(), Process.get(:engram_after_commit, [])}
      after
        if owner?, do: Process.delete(:engram_after_commit)
      end

    # The key is gone, so a callback that opens its own with_tenant gets a
    # fresh transaction and its own queue.
    if owner? and match?({:ok, _}, result), do: run_after_commit(callbacks)
    result
  end

  @tenant_enter "SELECT set_config('app.current_tenant', $1, true), " <>
                  "set_config('role', 'engram_app', true)"
  @request_bounds ", set_config('statement_timeout', $2, true), " <>
                    "set_config('lock_timeout', $3, true)"
  # Takes the shared write lock, then reads the rotation's state: see the
  # function's migration for why that needs a function.
  @dek_gate ", g.open, g.locked, g.generation FROM dek_write_gate(($1::text)::uuid) AS g"
  @tenant_enter_bounded @tenant_enter <> @request_bounds
  @tenant_enter_gated @tenant_enter <> @dek_gate
  @tenant_enter_gated_bounded @tenant_enter_bounded <> @dek_gate

  @doc """
  Sets the server-side bounds every later tenant transaction in this process
  applies with `SET LOCAL`: `statement_timeout` and `lock_timeout`, in ms
  (`Engram.RuntimeConfig.request_db_bounds/1`), or clears them (`nil`: the
  session defaults). Set per request by `EngramWeb.Plugs.StatementTimeout`;
  the values ride the tenant-enter round trip, so they cost nothing extra.
  A statement cancelled by either is re-raised as `Engram.Repo.ShedError`
  (429 + retry-after), not a 500: it is load, not a fault.
  """
  @spec put_db_bounds(
          %{
            required(:statement) => pos_integer(),
            required(:lock) => pos_integer(),
            optional(:class) => atom()
          }
          | nil
        ) :: :ok
  def put_db_bounds(nil) do
    Process.delete(:engram_db_bounds)
    :ok
  end

  def put_db_bounds(%{statement: s, lock: l} = bounds)
      when is_integer(s) and s > 0 and is_integer(l) and l > 0 do
    Process.put(:engram_db_bounds, bounds)
    :ok
  end

  # Literal statements, not one built at runtime: the SQL is fixed text. The
  # rotation probe stays the LAST column (tenant_transaction/2 reads it).
  defp enter_tenant(uuid, gated?), do: enter_tenant(uuid, gated?, Process.get(:engram_db_bounds))

  defp enter_tenant(uuid, false, nil), do: query!(@tenant_enter, [uuid], source: "tenant_enter")

  defp enter_tenant(uuid, true, nil),
    do: query!(@tenant_enter_gated, [uuid], source: "tenant_enter")

  defp enter_tenant(uuid, false, %{statement: s, lock: l}),
    do: query!(@tenant_enter_bounded, [uuid, "#{s}ms", "#{l}ms"], source: "tenant_enter")

  defp enter_tenant(uuid, true, %{statement: s, lock: l}),
    do: query!(@tenant_enter_gated_bounded, [uuid, "#{s}ms", "#{l}ms"], source: "tenant_enter")

  @doc """
  Runs `fun`, re-raising a statement the request's own bound cancelled
  (SQLSTATE 57014 `statement_timeout`, 55P03 `lock_timeout`) as
  `Engram.Repo.ShedError` and counting it (`[:engram, :repo, :shed]`). Only
  under a request bound, so a worker that rescues `:lock_not_available` itself
  (NOWAIT sweeps) still sees the Postgrex error. Every tenant transaction
  runs through it; wrap a request-path plain `Repo.transaction` whose
  statements run outside a tenant leg (an advisory lock) in it too.
  """
  def shed_on_bound(fun) do
    fun.()
  rescue
    e in Postgrex.Error ->
      bounds = Process.get(:engram_db_bounds)

      if bounds && shed_code?(e) do
        code = e.postgres.code

        :telemetry.execute([:engram, :repo, :shed], %{count: 1}, %{
          code: code,
          class: Map.get(bounds, :class, :unknown)
        })

        reraise Engram.Repo.ShedError, [code: code], __STACKTRACE__
      else
        reraise e, __STACKTRACE__
      end
  end

  defp shed_code?(%Postgrex.Error{postgres: %{code: code}}),
    do: code in [:query_canceled, :lock_not_available]

  defp shed_code?(_), do: false

  defp tenant_transaction(uuid, fun) do
    # Decided before the transaction opens: inside it, in_transaction? is
    # always true.
    exit_source = tenant_exit_source()
    # Taken here so a block nested inside never sees it.
    requested? = Process.delete(:engram_tenant_snapshot) == true
    snapshot? = requested? and real_top_level?(exit_source)

    # Observability, and what a test sees of a snapshot the sandbox cannot
    # open (every sandbox transaction is a savepoint): `applied` is false
    # only for a block nested in another transaction.
    if requested?,
      do:
        :telemetry.execute([:engram, :repo, :tenant_snapshot], %{count: 1}, %{applied: snapshot?})

    Process.put(:engram_tenant, uuid)

    try do
      # `source:` is purely observability. Ecto reads it straight off the query
      # opts (`Ecto.Adapters.SQL.log/5`) and opentelemetry_ecto appends it to
      # the span name — there is no per-query naming hook, so without it these
      # statements render as bare `engram.repo.query`. Transaction opts reach
      # the same code path via `checkout_or_transaction/4`, so this also names
      # the begin/commit pair.
      #
      # Worth the three keywords: a 2026-08-02 trace audit found 3,069 of 5,389
      # repo.query spans anonymous over 23h, almost all of them this block on
      # the hot path (13 per GET /api/sync/manifest). Anonymous spans got read
      # as background-job noise; they are actually 7.9ms of tenant setup
      # against 5.1ms of real data queries.
      transaction(
        fn ->
          # `set_config(..., true)` == SET LOCAL, but as a regular SELECT it
          # takes a bind parameter (no string interpolation) and applies the
          # tenant + the engram_app role drop in a single round trip.
          # Superusers bypass RLS even with FORCE — the role drop scopes
          # enforcement to this transaction.
          #
          # Under `RotationGate.gated/1` the same statement also takes the
          # user's shared write lock and reads their DEK rotation's state (a
          # primary-key probe), so a write learns of a rotation on another
          # node without a separate round trip, and holds one off until it
          # commits.
          # `users` carries no RLS, so the role drop does not hide the row.
          gated? = Process.get(:engram_write_gate, false)

          # `with_tenant_snapshot!/2`: the first statement of the transaction.
          _ =
            if snapshot?,
              do:
                query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [],
                  source: "tenant_snapshot"
                )

          %{rows: [row]} = enter_tenant(uuid, gated?)

          if gated?, do: Engram.Crypto.RotationGate.entered!(uuid, Enum.take(row, -3))

          # A key rotation's sweeps: stop if another run took over.
          case Process.get(:engram_dek_rotation_run) do
            {^uuid, slice} -> Engram.Crypto.RotationLock.assert_held!(uuid, slice)
            _ -> :ok
          end

          result = fun.()

          # A block nested in a plain `Repo.transaction` joins the outer
          # transaction (no SAVEPOINT; in the test sandbox it is a savepoint,
          # which a SET LOCAL survives too), so nothing ends here and the
          # SET LOCALs stay in force until the OUTER transaction ends. Such a
          # block resets both settings itself (#1761): otherwise the rest of
          # the outer transaction keeps the tenant scope and the engram_app
          # role while the app believes it is unscoped.
          # `set_config('role', 'none', true)` == SET LOCAL ROLE NONE; '' and
          # not NULL for the tenant because the tenant policies never match ''
          # and `api_keys_discovery` reads coalesce(..., '') = '' as "no
          # tenant".
          #
          # A real top-level block skips it: its own COMMIT or ROLLBACK is the
          # reset. That means such a block reaches COMMIT still as engram_app
          # with the tenant set, while in the sandbox it reaches it reset. So
          # a future DEFERRABLE constraint or deferred (constraint) trigger
          # would run as the tenant in prod but as the session role in tests,
          # and the suite would not see the difference. There are none today.
          _ =
            if exit_source do
              query!(
                "SELECT set_config('role', 'none', true), " <>
                  "set_config('app.current_tenant', '', true)",
                [],
                source: exit_source
              )
            end

          result
        end,
        source: "tenant_txn"
      )
    after
      Process.delete(:engram_tenant)
      Process.delete(:engram_dek_gate)
    end
  end

  # nil when this block opens the real top-level transaction (COMMIT resets
  # everything, no statement needed); otherwise the span source of the reset.
  #
  # Fails closed: the reset is skipped only on `DBConnection.ConnectionPool`
  # (DBConnection's default, and what prod runs), where a top-level
  # transaction is known to be a real BEGIN. Any other pool keeps it.
  #
  # The test sandbox (`DBConnection.Ownership`) runs EVERY transaction as a
  # savepoint inside the test's own, so there the reset stays: skipping it
  # would leave engram_app as the role for the rest of the test. It gets its
  # own source so query-budget tests can tell a sandbox-only round trip, which
  # never happens in prod, from a real nested one.
  defp tenant_exit_source do
    if in_transaction?() do
      "tenant_exit"
    else
      case Ecto.Adapter.lookup_meta(get_dynamic_repo()).opts[:pool] do
        DBConnection.ConnectionPool -> nil
        DBConnection.Ownership -> "tenant_exit_sandbox"
        _unknown -> "tenant_exit"
      end
    end
  end

  # A real BEGIN: the app pool's top level (`tenant_exit_source/0` nil), or a
  # test's `Ecto.Adapters.SQL.Sandbox.unboxed_run/2`, which runs outside the
  # sandbox's transaction and says so with `:engram_unboxed_top_level`
  # (test-only; `Engram.Repo.SnapshotTest`).
  defp real_top_level?(exit_source),
    do: is_nil(exit_source) or Process.get(:engram_unboxed_top_level, false)

  defp run_after_commit(queue) do
    queue
    |> Enum.reverse()
    |> Enum.each(fn fun ->
      try do
        fun.()
      rescue
        e -> log_after_commit_failure(Metadata.safe_reason(e))
      catch
        kind, reason ->
          log_after_commit_failure("#{kind}: #{Metadata.safe_exit_reason(reason)}")
      end
    end)
  end

  defp log_after_commit_failure(reason) do
    Logger.error(
      "after_commit callback failed; the transaction had already committed",
      Metadata.with_category(:error, :data, reason: reason)
    )
  end

  @doc """
  Safety net — raises if a tenant-scoped table is queried without
  `with_tenant/2`, `cross_tenant/1`, or an explicit `skip_tenant_check: true`.
  Uses process dict (zero-cost) rather than a DB query.
  """
  @impl true
  def prepare_query(_operation, query, opts) do
    if tenant_required?(query) do
      cond do
        # Properly scoped — the hot path. No telemetry, no overhead.
        not is_nil(Process.get(:engram_tenant)) ->
          :ok

        # Deliberate bypass (admin/cron/auth). Count it: a regression that adds
        # skip_tenant_check to a user-facing read shows up as a rate change on a
        # tenant table that should never be skipped on the request path.
        #
        # Two spellings, one meaning. The keyword is per-query; `cross_tenant/1`
        # is a block covering everything inside it. They emit the SAME event on
        # purpose — the metric measures how much of the system runs outside a
        # tenant scope, and splitting it per spelling would reset that baseline
        # to zero mid-migration and hide the answer.
        Keyword.get(opts, :skip_tenant_check, false) or
            Process.get(:engram_cross_tenant, false) ->
          emit_tenant_event(:tenant_check_skipped, query)

        # A tenant table queried with no scope and no bypass — the highest
        # severity failure mode in a multi-tenant system. Make it speak (a
        # tripwire metric + log) before the structural guard raises, instead of
        # relying on the unhandled-exception path alone.
        true ->
          emit_tenant_event(:tenant_guard_violation, query)

          Logger.error(
            "tenant_guard_violation",
            Metadata.with_category(:error, :boot, table: table_of(query))
          )

          raise Engram.TenantError,
            message: "Tenant context not set! Use Repo.with_tenant/2 for tenant-scoped queries."
      end
    end

    {query, custom_plan(query, opts)}
  end

  # A lookup of `notes` by key runs unnamed: a custom plan every call, never
  # the generic plan of a reused prepared statement (`Engram.Notes.Keys.lookup?/1`).
  defp custom_plan(query, opts) do
    if Engram.Notes.Keys.lookup?(query),
      do: Keyword.put_new(opts, :prepare, :unnamed),
      else: opts
  end

  @tenant_table_strings Enum.map(@tenant_tables, &Atom.to_string/1)

  defp tenant_required?(%Ecto.Query{from: %{source: {table, _}}}) do
    table in @tenant_table_strings
  end

  defp tenant_required?(_), do: false

  defp table_of(%Ecto.Query{from: %{source: {table, _}}}), do: table
  defp table_of(_), do: nil

  defp emit_tenant_event(event, query) do
    :telemetry.execute([:engram, :repo, event], %{count: 1}, %{table: table_of(query)})
  end
end
