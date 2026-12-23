defmodule Engram.QueryPlan do
  @moduledoc """
  Test helper: the plan Postgres would use for a statement the app really sends.

  Pair it with `Engram.QueryRecorder`: record a public call, pick the statement,
  then ask which index serves it. A partial index only helps when the query's
  WHERE implies the index predicate, which a behaviour test cannot see.

  The plan is the GENERIC one (`plan_cache_mode = force_generic_plan`), with
  every parameter bound to NULL. A one-off EXPLAIN inlines the values, so a
  parameter can appear to match a partial predicate that a reused prepared
  statement never would. `enable_seqscan = off` because a test table is tiny
  and a seq scan would win on cost alone; what is asserted is whether an index
  CAN serve the statement.
  """

  import ExUnit.Assertions, only: [assert: 2, refute: 2]

  alias Engram.Repo

  @doc """
  The generic plan for `sql`. `analyze:` names tables to ANALYZE first, so a
  test that seeded rows gets real statistics instead of the empty-table guess.
  `bitmapscan: false` rules out a bitmap scan of a DIFFERENT index, for a
  statement whose index scan the planner costs as several descents (`= ANY($n)`
  is costed as 10) and a tiny test table makes one bitmap over the whole
  vault cheaper. The question stays the same: can the named index serve it.

  `fresh: true` makes the plan depend only on THIS test's rows. Without it,
  the planner also sees the physical state earlier tests in the same
  partition left behind, which the sandbox rollback does not undo: dead
  index pages from rolled-back inserts (index cost reads the physical size),
  heap pages those rows freed (this test's rows land scattered in them, so
  the ANALYZE correlation varies), and the visibility map of vacuumed pages.
  A plan test flipped that way when new test files reshuffled partitions
  (DrainTest and BackfillCrdtHeadIndexTest on #2424). `fresh` rewrites each
  `analyze:` table with `CLUSTER ... USING` its primary key inside the
  test's transaction (rolled back with it): a new heap and new indexes
  holding only this test's rows, in key order, as a table written in uuidv7
  order is in prod. The plan runs in a savepoint rolled back after it, so
  the rewrite and its ACCESS EXCLUSIVE lock end with the plan; use it from
  `async: false` tests only all the same.

  `heap_order:` maps a table to the index `fresh` clusters it on instead of
  its primary key, for a table whose prod heap order is NOT its primary
  key's (a random uuid key). In key order every index scan reads the heap
  sequentially, so a plan that must avoid random heap reads (a covering
  index) wins by a page or two and flips when an index grows a page (#3259).

  `seqscan: true` keeps seq scans on, to ask which plan Postgres picks.

  `without:` names indexes the planner may not use (marked invalid until the
  plan is rolled back): the rival plan, for a failing test's diagnostics.
  `sizes: true` appends the pages of each `analyze:` table and its indexes.

  `role:` plans as that role (for example `engram_maintenance`, the
  cross-tenant sweeps' login) so its RLS policies shape the plan.

  `all_visible: true` tells the planner every heap page of each `analyze:`
  table is all-visible (`pg_class.relallvisible`, rolled back with the
  plan), as a vacuumed prod table mostly is. `fresh` leaves the visibility
  map empty, so an index-only scan would be costed like a heap read and a
  covering index would look no better than any other.
  """
  @spec generic_plan(String.t(), keyword()) :: String.t()
  def generic_plan(sql, opts \\ []) do
    nulls =
      ~r/\$(\d+)/
      |> Regex.scan(sql, capture: :all_but_first)
      |> Enum.map(fn [n] -> String.to_integer(n) end)
      |> Enum.max(fn -> 0 end)
      |> then(&List.duplicate("NULL", &1))

    args = if nulls == [], do: "", else: "(" <> Enum.join(nulls, ", ") <> ")"
    name = "plan_#{System.unique_integer([:positive])}"

    rolled_back(fn ->
      fresh? = Keyword.get(opts, :fresh, false)
      heap_order = Keyword.get(opts, :heap_order, %{})
      tables = Keyword.get(opts, :analyze, [])

      for table <- tables do
        if fresh?, do: fresh!(table, heap_order[table]), else: Repo.query!("ANALYZE #{table}")

        # Rolled back with the savepoint (catalog rows are transactional).
        if Keyword.get(opts, :all_visible, false),
          do:
            Repo.query!(
              "UPDATE pg_class SET relallvisible = relpages WHERE oid = '#{table}'::regclass"
            )
      end

      Enum.each(Keyword.get(opts, :without, []), &rule_out!/1)
      sizes = if Keyword.get(opts, :sizes, false), do: "\n" <> sizes(tables), else: ""

      # The role the statement really runs as, so its RLS policies apply
      # (a superuser plan skips them). Set after ANALYZE, which needs the owner.
      if role = Keyword.get(opts, :role),
        do: Repo.query!("SET LOCAL SESSION AUTHORIZATION #{role}")

      Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")

      unless Keyword.get(opts, :seqscan, false),
        do: Repo.query!("SET LOCAL enable_seqscan = off")

      unless Keyword.get(opts, :bitmapscan, true),
        do: Repo.query!("SET LOCAL enable_bitmapscan = off")

      Repo.query!("PREPARE #{name} AS " <> sql)

      try do
        plan_text(Repo.query!("EXPLAIN EXECUTE #{name}#{args}")) <> sizes
      after
        # Not `query!`: after a failed EXPLAIN the transaction is aborted, and
        # a DEALLOCATE error would hide the EXPLAIN's own.
        Repo.query("DEALLOCATE #{name}")
      end
    end)
  end

  @doc """
  The custom and the generic plan of the statement `fun` sends: runs `fun`
  `runs:` times (default 7, past the 5 custom plans Postgres tries first),
  takes the last statement of this process whose SQL matches `pattern`, and
  returns `%{custom:, generic:}`.

    * `custom`: a one-off parameterised EXPLAIN with the recorded values,
      the plan each of the first 5 executions of a prepared statement gets;
    * `generic`: `generic_plan/2` (a fresh `PREPARE` under
      `force_generic_plan`, seq scans left on), the plan with no values a
      6th or later execution may switch to.

  Neither reads the prepared statement the runs built: asserting BOTH plans
  proves the statement reads the right index whichever plan Postgres picks
  after the 5th execution, not which one it picked. `seqscan: false` plans
  both with seq scans off, for a statement the planner costs as matching
  most of the table: on a test-sized table a seq scan and sort is then the
  cheaper plan, and the verdict turns on statistics other tests left behind
  (`subscriptions` vacuumed or ANALYZEd while empty costs a per-row EXISTS
  at 0). It then asks whether the index CAN serve each plan.
  `no_generic: true` also asks that: it fails if any named statement with this SQL ran on a generic
  plan (`pg_prepared_statements.generic_plans`), for a statement the app
  must run unnamed (`Engram.Notes.Keys.lookup?/1`), where only the 7 runs
  can show it.
  """
  @spec after_runs((-> term()), Regex.t(), keyword()) :: %{
          custom: String.t(),
          generic: String.t()
        }
  def after_runs(fun, pattern, opts \\ []) do
    %{sql: sql, params: params} =
      Enum.reduce(1..Keyword.get(opts, :runs, 7), nil, fn _, _ ->
        {_, queries} = Engram.QueryRecorder.record(fun)
        me = self()
        queries |> Enum.filter(&(&1.pid == me and &1.sql =~ pattern)) |> List.last()
      end) || flunk("no statement matched #{inspect(pattern)}")

    if Keyword.get(opts, :no_generic, false) do
      %{rows: [[n]]} =
        Repo.query!(
          "SELECT coalesce(sum(generic_plans), 0)::int FROM pg_prepared_statements WHERE statement = $1",
          [sql]
        )

      if n > 0, do: flunk("ran on a generic plan #{n} times:\n#{sql}")
    end

    seqscan? = Keyword.get(opts, :seqscan, true)
    %{custom: custom_plan(sql, params, seqscan?), generic: generic_plan(sql, seqscan: seqscan?)}
  end

  defp custom_plan(sql, params, seqscan?) do
    rolled_back(fn ->
      unless seqscan?, do: Repo.query!("SET LOCAL enable_seqscan = off")
      Repo.query!("EXPLAIN " <> sql, params).rows |> List.flatten() |> Enum.join("\n")
    end)
  end

  # `fun`'s result, in a savepoint rolled back after it: its SET LOCALs (and
  # a `fresh` CLUSTER, ANALYZE and their locks) end with the plan instead of
  # lasting to the end of the test. A raw SAVEPOINT, not `Repo.rollback/1`:
  # that would mark an enclosing Ecto transaction (`Repo.with_tenant!/2`) as
  # rolling back too. Inside `Repo.transaction/1`, because the sandbox wraps
  # (and releases) each statement run outside one in its own savepoint.
  defp rolled_back(fun) do
    savepoint = "query_plan_#{System.unique_integer([:positive])}"

    {:ok, result} =
      Repo.transaction(fn ->
        Repo.query!("SAVEPOINT #{savepoint}")

        try do
          fun.()
        after
          Repo.query!("ROLLBACK TO SAVEPOINT #{savepoint}")
          Repo.query!("RELEASE SAVEPOINT #{savepoint}")
        end
      end)

    result
  end

  defp flunk(message), do: raise(ExUnit.AssertionError, message: message)

  @doc """
  How prod runs `sql`: as `engram_app` with `user_id`'s tenant set (FORCE
  RLS on), `EXPLAIN (ANALYZE, BUFFERS)` with the recorded `params`, as a
  custom plan and as a forced generic plan (`PREPARE` under
  `plan_cache_mode = force_generic_plan`, then `EXECUTE` with the same
  values), after `DISCARD PLANS`, with seq scans off (a Seq Scan left in
  the plan means no index can serve it). Returns `%{custom:, generic:}` plan texts.

  A plan read as the suite's superuser skips RLS, so it cannot show a qual
  the security barrier keeps from driving an index: under RLS a qual that
  applies a non-leakproof function (`byteacat`, `uuid_send`, most casts) to
  a column is evaluated only after the policy's own quals, so it is never an
  index condition and the scan falls back to the tenant's index
  (`docs/context/rls-leakproof-index-quals.md`). Read-only statements only:
  the run rolls back, but an EXPLAIN ANALYZE executes the statement.
  `analyze: false` plans with a bare `EXPLAIN`, which never executes: the
  way to plan a data-modifying statement.

  `role:` plans as another role (`engram_maintenance`, the cross-tenant
  sweeps' login, whose `maintenance_all` policy is `USING (true)`; the
  tenant setting is then inert). `sort: false` plans with both sort methods
  off, as a statement the app runs under those `SET LOCAL`s
  (`OrphanSweep`'s trashed page). `costs: true` keeps the cost estimates
  (a failing plan test's diagnostics). `summary: true` adds the summary
  (`Planning Time`, read with `planning_ms/1`).
  """
  @spec rls_plans(Ecto.UUID.t(), String.t(), list(), keyword()) :: %{
          custom: String.t(),
          generic: String.t()
        }
  def rls_plans(user_id, sql, params, opts \\ []) do
    name = "rls_plan_#{System.unique_integer([:positive])}"
    costs = if Keyword.get(opts, :costs, false), do: "ON", else: "OFF"
    summary = if Keyword.get(opts, :summary, false), do: "ON", else: "OFF"

    explain =
      if Keyword.get(opts, :analyze, true),
        do: "EXPLAIN (ANALYZE, BUFFERS, COSTS #{costs}, TIMING OFF, SUMMARY #{summary}) ",
        else: "EXPLAIN (COSTS #{costs}) "

    rolled_back(fn ->
      Repo.query!("SET LOCAL SESSION AUTHORIZATION #{Keyword.get(opts, :role, "engram_app")}")
      Repo.query!("SELECT set_config('app.current_tenant', $1, true)", [user_id])
      Repo.query!("DISCARD PLANS")
      # A test table is a page or two, where a seq scan wins on cost alone.
      # Off, a Seq Scan still in the plan means no index can serve it.
      Repo.query!("SET LOCAL enable_seqscan = off")

      # `bitmapscan: false`, as `generic_plan/2` takes it: a sandboxed table
      # is never all-visible, so on a few hundred rows a bitmap heap scan
      # ties an index-only one on cost and the pick flaps by test order; off,
      # the question asked is whether an index answers every column.
      unless Keyword.get(opts, :bitmapscan, true),
        do: Repo.query!("SET LOCAL enable_bitmapscan = off")

      unless Keyword.get(opts, :sort, true),
        do:
          Repo.query!(
            "SELECT set_config('enable_sort', 'off', true), " <>
              "set_config('enable_incremental_sort', 'off', true)"
          )

      custom = plan_text(Repo.query!(explain <> sql, params))

      Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")
      Repo.query!("PREPARE #{name} AS " <> sql)

      try do
        # EXECUTE takes no protocol parameters: the values go in as literals
        # of the types the PREPARE inferred.
        %{rows: [[types]]} =
          Repo.query!(
            "SELECT parameter_types::text[] FROM pg_prepared_statements WHERE name = $1",
            [name]
          )

        args = Enum.zip_with(params, types, &literal/2)
        execute = if args == [], do: name, else: "#{name}(#{Enum.join(args, ", ")})"
        %{custom: custom, generic: plan_text(Repo.query!(explain <> "EXECUTE " <> execute))}
      after
        Repo.query("DEALLOCATE #{name}")
      end
    end)
  end

  defp literal(nil, type), do: "NULL::#{type}"

  defp literal(list, type) when is_list(list) do
    elem_type = String.trim_trailing(type, "[]")
    "ARRAY[#{Enum.map_join(list, ", ", &literal(&1, elem_type))}]::#{type}"
  end

  defp literal(<<_::128>> = uuid, "uuid"), do: "'#{Ecto.UUID.load!(uuid)}'::uuid"
  defp literal(bin, "bytea") when is_binary(bin), do: "'\\x#{Base.encode16(bin)}'::bytea"
  defp literal(bin, type) when is_binary(bin), do: "'#{String.replace(bin, "'", "''")}'::#{type}"
  defp literal(%DateTime{} = t, type), do: "'#{DateTime.to_iso8601(t)}'::#{type}"
  defp literal(%NaiveDateTime{} = t, type), do: "'#{NaiveDateTime.to_iso8601(t)}'::#{type}"
  defp literal(value, type) when is_number(value) or is_boolean(value), do: "#{value}::#{type}"

  @doc """
  `plan` (`EXPLAIN ANALYZE`) without its `(never executed)` nodes: what the
  statement read, for one whose other arm a flag it carries switches off
  (`Engram.Folders.WalkSql.named_probe/1`; a generic plan keeps both arms).
  """
  @spec executed(String.t()) :: String.t()
  def executed(plan) do
    plan
    |> String.split(~r/\n(?=\s*->)/)
    |> Enum.reject(&(&1 =~ "(never executed)"))
    |> Enum.join("\n")
  end

  @doc "The top node's `shared hit + read` buffer count of an `rls_plans/3` plan."
  @spec buffers(String.t()) :: non_neg_integer()
  def buffers(plan) do
    case Regex.run(~r/Buffers: shared ([^\n]+)/, plan) do
      [_, counts] ->
        ~r/(?:hit|read)=(\d+)/
        |> Regex.scan(counts)
        |> Enum.map(fn [_, n] -> String.to_integer(n) end)
        |> Enum.sum()

      nil ->
        0
    end
  end

  @doc "The `Planning Time` (ms) of an `rls_plans/4` plan read with `summary: true`."
  @spec planning_ms(String.t()) :: float()
  def planning_ms(plan) do
    [_, ms] = Regex.run(~r/Planning Time: ([\d.]+) ms/, plan)
    String.to_float(ms)
  end

  defp plan_text(%{rows: rows}), do: rows |> List.flatten() |> Enum.join("\n")

  @doc """
  The statements the calling process recorded whose SQL reads `table`, in
  order. The recorder's telemetry handler sees every process's queries, so an
  async sibling test's reads would otherwise land in this list.
  """
  @spec reading([map()], String.t()) :: [String.t()]
  def reading(queries, table) do
    me = self()
    for %{sql: sql, pid: ^me} <- queries, sql =~ ~s(FROM "#{table}"), do: sql
  end

  @doc """
  `table` rewritten as `fresh: true` does (CLUSTER on its primary key, or on
  `index`: see `heap_order:` in `generic_plan/2`), then ANALYZEd: statistics
  and physical layout from this test's rows only, for a test that reads a plan some other way (a recorded
  custom plan). Inside the test's transaction, rolled back with it. CLUSTER
  holds an ACCESS EXCLUSIVE lock to the end of the test: `async: false` only.
  """
  @spec fresh!(String.t(), String.t() | nil) :: :ok
  def fresh!(table, index \\ nil) do
    Repo.query!(~s(CLUSTER "#{table}" USING "#{index || pkey(table)}"))
    Repo.query!("ANALYZE #{table}")
    :ok
  end

  @doc """
  The visibility map of `tables` counted as fully set (`relallvisible =
  relpages`), for a test that asserts an index-only scan. A sandbox cannot
  VACUUM, so no page of a test's rows is all-visible and the planner costs
  every index-only scan as a heap fetch per row: it then ties with a plain
  index scan of another index at the cost floor, and which one wins turns
  on statistics earlier tests left behind (CI drew `note_attrs_pkey` over
  the field catalog's partial index that way). Prod's cold rows are
  all-visible. Run it after the ANALYZE (`fresh!/1`), which resets the
  count. It changes only the planner's cost estimate (an UPDATE of
  `pg_class.relallvisible` inside the test's transaction, rolled back with
  it), never the visibility map itself or any data: the executor still
  checks each heap page.
  """
  @spec all_visible!([String.t()]) :: :ok
  def all_visible!(tables) do
    Repo.query!(
      "UPDATE pg_class SET relallvisible = relpages " <>
        "WHERE relname = ANY($1) AND relnamespace = 'public'::regnamespace",
      [tables]
    )

    :ok
  end

  @doc """
  `tables` as a vacuumed prod table looks to the planner: each rewritten
  and ANALYZEd from this test's rows (`fresh!/1`), then its visibility map
  counted as set (`all_visible!/1`), for a test that asserts an index-only
  scan. One heap pass per table: a `REINDEX TABLE` read the partition's
  whole heap, every earlier test's dead rows included, once per index
  (`notes` has dozens). Inside the test's transaction, rolled back with it;
  `async: false` only.
  """
  @spec vacuumed!([String.t()]) :: :ok
  def vacuumed!(tables) do
    Enum.each(tables, &fresh!/1)
    all_visible!(tables)
  end

  @doc """
  Prod's statistics shape on `folders`: `n_distinct` of `user_id` and
  `vault_id` set (40 tenants: a tenant or a vault is a fraction of the
  table; -1: every row looks unique), then ANALYZE. Callers pin the table
  first (`fresh!/1`), so no earlier test's dead rows decide the plan. The
  visibility map is left as the inserts left it, so a partial index wins on
  its keys, not on an index-only read. Inside the test's transaction,
  rolled back with it.
  """
  @spec folders_tenant_shape!(integer(), integer()) :: :ok
  def folders_tenant_shape!(users, vaults) do
    for {col, n} <- [user_id: users, vault_id: vaults],
        do: Repo.query!("ALTER TABLE folders ALTER COLUMN #{col} SET (n_distinct = #{n})")

    Repo.query!("ANALYZE folders")
    :ok
  end

  @doc """
  Dead explicit entries in the folder indexes: `n` explicit folder rows of
  another tenant, inserted and rolled back (a savepoint inside the test's
  transaction). The sandbox never vacuums them, as CI's runs never do. A
  partial index holding dead entries is costed as a read of all its pages.
  """
  @spec dead_explicit_folders!(pos_integer()) :: :ok
  def dead_explicit_folders!(n) do
    other = Engram.Factory.insert(:user)
    vault = Engram.Factory.insert(:vault, user: other)

    Repo.transaction(fn ->
      Repo.query!(
        "INSERT INTO folders (vault_id, user_id, name_ciphertext, name_nonce, name_hmac, " <>
          "dek_version, explicit) SELECT $1, $2, '\\x00', '\\x00', " <>
          "decode(md5(i::text), 'hex'), 1, true FROM generate_series(1, $3) i",
        [Ecto.UUID.dump!(vault.id), Ecto.UUID.dump!(other.id), n]
      )

      Repo.rollback(:dead)
    end)

    :ok
  end

  @doc """
  Every read of notes is keyed: no seq scan, and every notes index read
  (index, index-only or bitmap index scan, a BitmapAnd arm included) has an
  Index Cond naming its index's leading column: `user_id` (and `vault_id`)
  on a `notes_user_*` index, `vault_id` on any other but `notes_pkey`, `id`
  on `notes_pkey`. A partial index read with no condition is every
  account's rows of that index; a `(user_id, vault_id, ...)` index read by
  `vault_id` alone is a skip scan over every tenant.
  """
  @spec assert_notes_reads_bound!(String.t(), String.t()) :: true
  def assert_notes_reads_bound!(plan, msg \\ "") do
    full = msg <> "\n" <> plan
    refute plan =~ "Seq Scan on notes", "seq scan on notes\n" <> full

    for [index, next] <-
          Regex.scan(
            ~r/(?:Index (?:Only )?Scan using|Bitmap Index Scan on) (notes_\w+)[^\n]*\n([^\n]*)/,
            plan,
            capture: :all_but_first
          ) do
      assert next =~ ~r/^\s*Index Cond: /, "notes read with no condition: #{index}\n" <> full

      bound? =
        cond do
          index == "notes_pkey" ->
            next =~ ~r/\bid = /

          index == "notes_by_name_key_live" ->
            next =~ "name_key ="

          String.starts_with?(index, "notes_user_") ->
            next =~ "user_id =" and next =~ "vault_id ="

          true ->
            next =~ "vault_id ="
        end

      assert bound?, "notes read not bound by its leading key: #{index} #{next}\n" <> full
    end

    true
  end

  @doc """
  Every `folders_explicit_user_vault` node in `plan` (index, index-only or
  bitmap index scan) has an Index Cond naming both `user_id` and `vault_id`.
  The index holds every tenant's explicit rows: read with no condition, or
  with `vault_id` alone (a skip scan), it walks the fleet.
  """
  @spec assert_explicit_index_bound!(String.t(), String.t()) :: true
  def assert_explicit_index_bound!(plan, msg \\ "") do
    for [next] <-
          Regex.scan(
            ~r/(?:Scan using folders_explicit_user_vault on folders\b|Bitmap Index Scan on folders_explicit_user_vault)[^\n]*\n([^\n]*)/,
            plan,
            capture: :all_but_first
          ) do
      assert next =~ ~r/^\s*Index Cond: / and next =~ "user_id =" and next =~ "vault_id =",
             "folders_explicit_user_vault not bound by user_id and vault_id: " <>
               next <> "\n" <> msg <> "\n" <> plan
    end

    true
  end

  @doc """
  Every read of folders is bound to the vault: each index scan, index-only
  scan and bitmap index scan (a BitmapAnd/BitmapOr arm included) on a
  folders index has a condition naming `vault_id`; `folders_user`
  (`user_id` alone, every folder of the tenant) is refused outright, and
  so is a seq scan or an index scan with no condition at all. A primary-key
  probe of named ids (`id = ANY (...)` alone) passes: the ids bound it.
  `diag` adds diagnostics to a failure message.
  """
  @spec assert_scans_vault_bound!(String.t(), (-> String.t())) :: true
  def assert_scans_vault_bound!(plan, diag \\ fn -> "" end) do
    msg = fn why -> why <> "\n" <> plan <> "\n" <> diag.() end

    refute plan =~ ~r/\bfolders_user\b(?!_)/, msg.("folders_user read")
    refute plan =~ "Seq Scan on folders", msg.("seq scan")

    scans = Regex.scan(~r/Scan using (folders\w*) on folders\b/, plan)
    bitmaps = Regex.scan(~r/Bitmap Index Scan on (folders\w*)/, plan)

    conds =
      Regex.scan(
        ~r/(?:Scan using folders\w* on folders\b|Bitmap Index Scan on folders\w*)[^\n]*\n\s*(?:Index|Recheck) Cond: ([^\n]*)/,
        plan,
        capture: :all_but_first
      )

    assert scans ++ bitmaps != [], msg.("no folders scan")
    assert length(conds) == length(scans) + length(bitmaps), msg.("a scan with no condition")

    for [cond] <- conds,
        do: assert(cond =~ "vault_id =" or pkey_probe?(cond), msg.("not vault-bound: " <> cond))

    true
  end

  # A primary-key probe of named ids (`id = ...` or `id = ANY (...)`, alone):
  # bounded by the ids, which the statement drew from a vault-bound read.
  defp pkey_probe?(cond),
    do: String.starts_with?(cond, "(id = ") and not String.contains?(cond, " AND ")

  defp pkey(table) do
    %{rows: [[pkey]]} =
      Repo.query!(
        "SELECT c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid " <>
          "WHERE i.indrelid = $1::text::regclass AND i.indisprimary",
        [table]
      )

    pkey
  end

  # The planner skips an invalid index. Not DROP INDEX: a primary key's index
  # goes only with its constraint and every foreign key on it.
  defp rule_out!(index) do
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE pg_index SET indisvalid = false WHERE indexrelid = $1::text::regclass",
        [index]
      )
  end

  defp sizes(tables) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT format('%s: relpages=%s reltuples=%s relallvisible=%s pages now=%s',
                      c.relname, c.relpages, c.reltuples, c.relallvisible,
                      pg_relation_size(c.oid) / current_setting('block_size')::int)
        FROM unnest($1::text[]) t
        JOIN pg_class c
          ON c.oid = t::regclass
          OR c.oid IN (SELECT indexrelid FROM pg_index WHERE indrelid = t::regclass)
        ORDER BY t, c.relkind DESC, c.relname
        """,
        [tables]
      )

    rows |> List.flatten() |> Enum.join("\n")
  end
end
