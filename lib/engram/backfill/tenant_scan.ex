defmodule Engram.Backfill.TenantScan do
  @moduledoc """
  Enumerate every user and run a tenant-scoped function inside each one's RLS
  context. The discovery half of every operator backfill.

  ## Why this exists (#1349)

  A backfill has to answer "who needs work?" before it can enqueue anything,
  and the obvious way to ask — one cross-tenant query with
  `skip_tenant_check: true` — **returns zero rows on prod**:

  - `skip_tenant_check: true` only bypasses Engram's application-level guard in
    `Engram.Repo.prepare_query/3`. It does not set `app.current_tenant`.
  - The policy on every tenant table is
    `USING (user_id::text = (SELECT current_setting('app.current_tenant', true)))`,
    which with no tenant set evaluates against NULL and filters every row.
  - `FORCE ROW LEVEL SECURITY` binds even the table owner, and the prod role
    has neither SUPERUSER nor BYPASSRLS.

  So the query succeeds, returns `[]`, and the backfill reports "nothing to
  do" on a database full of rows needing work. See
  `docs/context/migrations-force-rls-data-dml.md` — the same trap, previously
  documented only for migrations.

  **Dev and CI cannot catch this.** Their Postgres user is a superuser, which
  bypasses RLS regardless of FORCE, so the broken version passes locally and in
  CI. What `test/engram/backfill/tenant_scan_test.exs` asserts instead is
  structural: that a scan emits no `[:engram, :repo, :tenant_check_skipped]`
  telemetry for a tenant table. That holds under a superuser and fails the
  moment someone reintroduces a cross-tenant read.

  `users` carries no RLS (it is absent from `Engram.Repo.tenant_tables/0`), so
  enumerating it needs no tenant context — which is what makes it a usable
  starting point.
  """

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Repo

  require Logger

  # User ids per keyset page (`stream_user_ids/0`).
  @user_page 1_000

  @doc """
  Call `fun` once per user id, inside that user's tenant context, and
  concatenate the lists it returns.

  `fun` receives the user id and must return a list. Any query it runs sees
  exactly that user's rows, on prod and in dev alike.
  """
  @spec flat_map_users((Ecto.UUID.t() -> list())) :: list()
  def flat_map_users(fun) when is_function(fun, 1) do
    # Each user is its own committed transaction, so a failure midway leaves
    # real work already done. The old single-statement INSERT was all-or-
    # nothing; this is not, so the progress count is logged BEFORE re-raising —
    # otherwise an operator gets a stacktrace and no way to tell whether the
    # run did nothing or almost everything. Every caller is idempotent, so
    # re-running from the top is safe; knowing how far it got is what decides
    # whether that is necessary.
    stream_user_ids()
    |> Enum.reduce({[], 0}, fn user_id, {acc, done} ->
      case Repo.with_tenant(user_id, fn -> fun.(user_id) end) do
        {:ok, rows} when is_list(rows) ->
          {[rows | acc], done + 1}

        {:ok, other} ->
          {[[other] | acc], done + 1}

        {:error, _} = err ->
          Logger.error(
            "tenant scan aborted at user #{user_id} after #{done} users " <>
              "(work already committed is NOT rolled back; re-running is safe): #{Engram.Logger.Metadata.safe_reason(err)}"
          )

          raise "tenant scan failed for #{user_id}: #{Engram.Logger.Metadata.safe_reason(err)}"
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    # concat, not List.flatten/1 — flatten would descend into nested lists a
    # caller legitimately returned as elements.
    |> Enum.concat()
  end

  @doc """
  Every row `query` returns, across all tenants.

  On the maintenance pool when one is configured (SaaS): ONE query, which its
  `maintenance_all` policies let see every tenant. Otherwise (self-host, dev)
  one query per user via `flat_map_users/1`, with an explicit `user_id`
  predicate on the first binding, so a database without the RLS policies
  still answers per user. The per-user loop cost 4 round trips per user per
  run on SaaS, every hour (2026-10-20 audit, P1-7).

  `query`'s first binding must have a `user_id` field. `run.(repo, query)`
  executes it (default `repo.all(query)`); a caller that pages passes its own,
  which then pages within one tenant or across all of them.
  """
  @spec all(Ecto.Query.t(), (module(), Ecto.Query.t() -> list())) :: list()
  def all(%Ecto.Query{} = query, run \\ fn repo, q -> repo.all(q) end) do
    case pool() do
      :per_user ->
        flat_map_users(fn user_id -> run.(Repo, where(query, [r], r.user_id == ^user_id)) end)

      {:fleet, maintenance} ->
        run.(maintenance, query)
    end
  end

  @doc """
  Where a cross-tenant sweep runs: `{:fleet, repo}` on the maintenance pool
  where one is configured (SaaS: one pass sees every tenant), else
  `:per_user` (self-host, dev: one pass per user inside that user's tenant).
  The one place that choice is made; never a cross-tenant read on the app
  pool, which FORCE RLS turns into zero rows (#1349).
  """
  @spec pool() :: :per_user | {:fleet, Engram.Repo.Maintenance}
  def pool do
    case Repo.maintenance() do
      Repo -> :per_user
      maintenance -> {:fleet, maintenance}
    end
  end

  @doc """
  Every user id, as one list. Only for a caller that needs the whole list at
  once (a shuffle); anything that walks users one by one takes
  `stream_user_ids/0`, which never holds them all. No tenant context needed:
  `users` is not a tenant table, so no RLS policy applies and no
  `prepare_query/3` guard fires.
  """
  @spec user_ids() :: [Ecto.UUID.t()]
  def user_ids, do: Enum.to_list(stream_user_ids())

  @doc """
  Every user id in key order, read lazily in keyset pages (`id > last ORDER
  BY id LIMIT page`, the primary key), so a walk over every user holds one
  page, not one list of every user (12-03 audit F7: 1M users would be a
  1M-element list per hourly run). Each page is its own statement, read
  when the walk reaches it. `last`: resume after that user id.
  """
  @spec stream_user_ids(:start | Ecto.UUID.t()) :: Enumerable.t()
  def stream_user_ids(last \\ :start) do
    page = Application.get_env(:engram, :tenant_scan_user_page, @user_page)

    last
    |> Stream.unfold(fn
      :done ->
        nil

      last ->
        ids = user_id_page(last, page)
        {ids, if(length(ids) == page, do: List.last(ids), else: :done)}
    end)
    |> Stream.flat_map(& &1)
  end

  defp user_id_page(last, page) do
    query = from(u in User, order_by: u.id, select: u.id, limit: ^page)
    query = if last == :start, do: query, else: where(query, [u], u.id > ^last)
    Repo.all(query)
  end

  @doc """
  One `worker` job (`args.user_id`) per user id, skipping a user whose job is
  executing (a per-user chain inserts its own successor while it executes, so
  `unique` cannot cover that state) and letting `unique` drop one whose job is
  pending. One insert per user: Oban's Basic engine ignores `unique` in
  `insert_all`. Returns how many users were asked for.
  """
  @spec enqueue_users(module(), [Ecto.UUID.t()]) :: non_neg_integer()
  def enqueue_users(worker, user_ids) when is_atom(worker) do
    jobs = Enum.map(user_ids, &{&1, worker.new(%{"user_id" => &1})})

    # Per job kind: a worker that runs several (`args.mode`) skips a user
    # only while a job of the SAME kind executes for them.
    executing =
      jobs
      |> Enum.map(fn {_uid, job} -> mode(job) end)
      |> Enum.uniq()
      |> Map.new(&{&1, executing_user_ids(worker, &1)})

    for {uid, job} <- jobs,
        not MapSet.member?(executing[mode(job)], uid),
        do: {:ok, _} = Oban.insert(job)

    length(user_ids)
  end

  defp mode(job), do: job |> Ecto.Changeset.get_field(:args) |> Map.get("mode")

  @doc """
  User ids (`args.user_id`) with an executing `worker` job. A per-user chain
  inserts its own successor while it executes, so `executing` cannot be a
  `unique` state; an `enqueue_missing/0` skips these users instead, or a
  second chain would run beside the first.
  """
  @spec executing_user_ids(module(), String.t() | nil) :: MapSet.t(String.t())
  def executing_user_ids(worker, mode \\ nil) when is_atom(worker) do
    from(j in Oban.Job,
      where: j.worker == ^inspect(worker) and j.state == "executing",
      # `args.mode`: one kind of job only (nil: a worker with no modes).
      where: fragment("?->>'mode' IS NOT DISTINCT FROM ?", j.args, ^mode),
      select: fragment("?->>'user_id'", j.args)
    )
    |> Repo.all()
    |> MapSet.new()
  end
end
