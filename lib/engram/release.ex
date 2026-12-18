defmodule Engram.Release do
  @moduledoc """
  DB release tasks for production (no Mix available in release).

  Two layers, run in order from `/entrypoint.sh`:

    1. `prepare_database/0` — idempotent cluster-level bootstrap.
       Creates the `engram_app` low-privilege role and wires
       DEFAULT PRIVILEGES so future-created tables/sequences auto-grant
       to it. Runs as the connecting role (typically the cluster
       master). Cluster-scoped concerns belong here, not in Ecto
       migrations — migrations stay pure schema and don't bake in
       env-specific role names.

    2. `migrate/0` — runs Ecto migrations. The baseline migration
       assumes `engram_app` already exists (prepare_database created
       it) so its GRANT statements resolve.

  Both tasks are invoked from `entrypoint.sh`:

      /app/bin/engram eval "Engram.Release.prepare_database()"
      /app/bin/engram eval "Engram.Release.migrate()"

  Local dev / CI reach the same code path via the `ecto.setup` Mix
  alias (`mix.exs`).

  ## How this code reaches an environment

  Both paths end at `terraform apply` in engram-app/engram-infra, which
  is the SOLE image-mover — nothing deploys by pushing to a container
  directly. The two chains differ in what they key on and whether a
  human is in the loop:

    * **staging-fastraid** — a merge to `main` that touches a deployable
      path (`lib`, `priv`, `config`, `frontend`, `Dockerfile`,
      `entrypoint.sh`, `.dockerignore`, `rel`, `mix.exs`, `mix.lock`)
      publishes `ghcr.io/engram-app/engram:<sha7>` and opens a
      `chore(staging-fastraid)` PR bumping `engram_saas_image_tag`.
      That PR auto-merges, and the apply recreates the container. A
      merge touching only CI or docs deliberately does NOT move staging
      — there are no new bytes to ship.

      This is keyed on the commit SHA, not the `mix.exs` version:
      release-please owns that version and keeps it sticky between
      cuts, so a version-keyed bump wrote the same string on every
      non-release merge, Terraform saw no diff, and staging could only
      ever move on a release.

    * **prod** — a `release-v*` tag runs `deploy-prod.yml`, which pushes
      `sha-<7>` to ECR and opens a prod bump PR. That PR is
      deliberately NOT auto-merged: it is the staging-first promotion
      gate, so prod only advances behind a human click after staging
      has been rolling on the same code.

  A green `deploy-prod` run therefore means "a PR was opened", not
  "prod moved" — check the infra PR, not this workflow's status.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Logger.Metadata

  require Logger

  @app :engram

  # NOINHERIT + LOGIN matches the historical baseline shape (preserved
  # for envs that rely on `engram_app` connecting directly).
  #
  # No PASSWORD here: creation is idempotent behind IF NOT EXISTS, so a
  # password set at creation time could never be rotated. It is applied
  # separately by `set_engram_app_password/1`, which runs on every boot from
  # ENGRAM_APP_DB_PASSWORD and no-ops when that is unset.
  @create_engram_app_role_sql """
  DO $$
  BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_app') THEN
      CREATE ROLE engram_app NOINHERIT LOGIN;
    END IF;
  END
  $$;
  """

  @grant_schema_usage_sql "GRANT USAGE ON SCHEMA public TO engram_app;"

  # DEFAULT PRIVILEGES are bound to the role that creates the object.
  # CURRENT_USER means the rule applies to whichever migrator role is
  # running this task — portable across AWS (engram_admin), FastRaid
  # (engram), and local dev (cluster superuser). Without this, every
  # new migration would need explicit GRANT statements to engram_app.
  @default_priv_tables_sql """
  ALTER DEFAULT PRIVILEGES FOR ROLE CURRENT_USER IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO engram_app;
  """

  @default_priv_sequences_sql """
  ALTER DEFAULT PRIVILEGES FOR ROLE CURRENT_USER IN SCHEMA public
    GRANT SELECT, USAGE ON SEQUENCES TO engram_app;
  """

  # The credential behind MAINTENANCE_DATABASE_URL on SaaS: the pool for work
  # that legitimately spans tenants (see `Engram.Repo.Maintenance`).
  #
  # Deliberately NO BYPASSRLS. RDS cannot grant it: the master is CREATEROLE,
  # not superuser, and PG16+ only lets a CREATEROLE role hand out an attribute
  # it holds itself. Cross-tenant reach comes instead from one permissive
  # `maintenance_all` policy per tenant table, scoped `TO engram_maintenance`
  # (migration 20260925150000). That also keeps the reach visible in the schema
  # and limited to the tables that carry the policy.
  #
  # Same shape as engram_app otherwise: NOINHERIT LOGIN, no memberships, no
  # CREATEROLE/CREATEDB, DML only. No PASSWORD at creation for the same
  # rotation reason; `set_engram_maintenance_password/1` applies it per boot.
  #
  # It must exist BEFORE `migrate/0`: `CREATE POLICY ... TO engram_maintenance`
  # fails on an unknown role. Every path that migrates (entrypoint.sh, the
  # `ecto.setup` and `test` aliases, CI) runs this first, as for engram_app.
  @create_engram_maintenance_role_sql """
  DO $$
  BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_maintenance') THEN
      CREATE ROLE engram_maintenance NOINHERIT LOGIN;
    END IF;
  END
  $$;
  """

  # Unlike engram_app, existing tables are granted HERE rather than by the
  # baseline dump: this role postdates the baseline, and on an established
  # database (prod, staging) no migration will recreate those tables. On a
  # fresh database this matches nothing and the DEFAULT PRIVILEGES below cover
  # every table the migrator then creates. Both are idempotent.
  @engram_maintenance_grants_sql [
    "GRANT USAGE ON SCHEMA public TO engram_maintenance;",
    "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO engram_maintenance;",
    "GRANT SELECT, USAGE ON ALL SEQUENCES IN SCHEMA public TO engram_maintenance;",
    """
    ALTER DEFAULT PRIVILEGES FOR ROLE CURRENT_USER IN SCHEMA public
      GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO engram_maintenance;
    """,
    """
    ALTER DEFAULT PRIVILEGES FOR ROLE CURRENT_USER IN SCHEMA public
      GRANT SELECT, USAGE ON SEQUENCES TO engram_maintenance;
    """
  ]

  # Owner of the analytics_events partitions (spec 2026-12-16, section 4). It
  # owns the two SECURITY DEFINER partition functions, so a bug or misuse in
  # them can touch nothing but analytics tables. NOLOGIN, no attributes; CREATE
  # on `public` is for creating month leaves.
  #
  # USAGE is explicit, like every other role here: prod's `public` was
  # recreated by the PG18 wipe with grants to named roles only, so PUBLIC holds
  # no USAGE there. Without it the functions, which run as this role, raise
  # 42501 at their first `public.` lookup (prod 0.118.0, every run). Fresh
  # databases keep PUBLIC's `=U`, which is why CI and staging never saw it.
  #
  # The membership grant is boot-critical, not a convenience: once the
  # analytics tables belong to this role, a migrator that holds no privilege on
  # them fails `GRANT ... ON ALL TABLES` above on every boot. Hence INHERIT TRUE
  # (PG16+ gives a CREATEROLE creator ADMIN only, no INHERIT/SET), and it runs
  # before the maintenance grant list. Migrations that reference the role also
  # create it if missing (n1-compat).
  @engram_analytics_owner_sql [
    """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_analytics_owner') THEN
        CREATE ROLE engram_analytics_owner NOLOGIN;
      END IF;
    END
    $$;
    """,
    "GRANT USAGE, CREATE ON SCHEMA public TO engram_analytics_owner;",
    "GRANT engram_analytics_owner TO CURRENT_USER WITH INHERIT TRUE, SET TRUE;"
  ]

  # The app role runs DML only, so it gets no CREATE on `public` or on the
  # database. `public` is where the owner's objects live (#3097: prod's PG18 wipe ran `GRANT ALL ON SCHEMA
  # public TO engram_app`). PUBLIC too, which a database upgraded from before
  # PG15 still grants. Temp tables are unaffected (pg_temp). Skipped when the
  # connecting role IS engram_app (a single-login install that owns its own
  # schema). A role with no right to revoke gets only a Postgres warning, which
  # nothing logs, so `revoke_app_schema_create/1` checks the outcome. A revoke
  # that errors (engram_app granted the right onward) must not stop boot either:
  # one statement each, so a failed one does not undo the other.
  @revoke_app_schema_create_sql """
  DO $$
  BEGIN
    IF current_user <> 'engram_app' THEN
      REVOKE CREATE ON SCHEMA public FROM engram_app, PUBLIC;
    END IF;
  END
  $$;
  """

  @revoke_app_database_create_sql """
  DO $$
  BEGIN
    IF current_user <> 'engram_app' THEN
      EXECUTE format('REVOKE CREATE ON DATABASE %I FROM engram_app', current_database());
    END IF;
  END
  $$;
  """

  # What still lets engram_app create objects the owner could resolve, after the
  # revoke above. By membership too: `has_schema_privilege` on a NOINHERIT role
  # ignores the roles it may SET. CREATE on the database counts because a schema
  # named after the owner comes before `public` in the default search_path.
  @app_create_left_sql """
  SELECT array_remove(ARRAY[
    CASE WHEN EXISTS (
      SELECT FROM pg_roles r
      WHERE pg_has_role('engram_app', r.oid, 'MEMBER')
        AND has_schema_privilege(r.oid, 'public', 'CREATE')
    ) THEN 'schema CREATE' END,
    CASE WHEN pg_has_role('engram_app',
      (SELECT nspowner FROM pg_namespace WHERE nspname = 'public'), 'MEMBER')
    THEN 'schema ownership' END,
    CASE WHEN EXISTS (
      SELECT FROM pg_roles r
      WHERE pg_has_role('engram_app', r.oid, 'MEMBER')
        AND has_database_privilege(r.oid, current_database(), 'CREATE')
    ) THEN 'database CREATE' END
  ], NULL)
  WHERE current_user <> 'engram_app'
  """

  # The role `Accounts.validate_api_key/1` switches to for its tenant-less
  # key_hash lookup (#1867). The #1867 contract migration scopes
  # `api_keys_discovery` TO it, so plain engram_app with no tenant sees zero
  # api_keys rows; only a transaction that explicitly
  # `SET LOCAL ROLE engram_key_lookup` gets the discovery read.
  #
  # NOLOGIN, no attributes, SELECT on api_keys only. That grant lives in
  # migration 20261006160000, because on a fresh database this runs before
  # api_keys exists. engram_app is granted membership WITH INHERIT FALSE (it
  # is NOINHERIT anyway; the grant says so explicitly): it may SET the role but
  # is never subject to its policies or privileges otherwise. A superuser (dev,
  # CI, single-credential self-host) may SET any role. On RDS the CREATEROLE
  # master that creates this role gets ADMIN on it (PG16+), which is what lets
  # it issue the GRANT.
  #
  # Migrations that reference it also create it if missing, for the same
  # n1-compat reason as engram_maintenance.
  @engram_key_lookup_sql [
    """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_key_lookup') THEN
        CREATE ROLE engram_key_lookup NOLOGIN;
      END IF;
    END
    $$;
    """,
    "GRANT USAGE ON SCHEMA public TO engram_key_lookup;",
    "GRANT engram_key_lookup TO engram_app WITH INHERIT FALSE, SET TRUE;"
  ]

  # The role `Billing.get_subscription_by_paddle_id/1` switches to for its
  # tenant-less Paddle-id lookup: the `engram_key_lookup` shape above, for
  # `subscriptions_discovery`. Its SELECT grant lives in migration
  # 20261210120200 (subscriptions may not exist yet on a fresh database).
  @engram_sub_lookup_sql [
    """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_sub_lookup') THEN
        CREATE ROLE engram_sub_lookup NOLOGIN;
      END IF;
    END
    $$;
    """,
    "GRANT USAGE ON SCHEMA public TO engram_sub_lookup;",
    "GRANT engram_sub_lookup TO engram_app WITH INHERIT FALSE, SET TRUE;"
  ]

  # The read-only login the kwsearch service (Tantivy keyword index) reads
  # `keyword_feed` with (search storage roadmap R3, security F13/F16). Only
  # where the Tantivy backend is configured: a self-host or a default-config
  # boot never creates it. NOINHERIT LOGIN, no attributes, no memberships,
  # out of every ALTER DEFAULT PRIVILEGES rule, so any table it might reach by
  # mistake answers permission denied. It reads every tenant's feed rows
  # through a SELECT-only policy scoped TO it (no WITH CHECK, no write
  # policy), not BYPASSRLS, which RDS cannot grant.
  #
  # After `migrate/0`, not before like engram_maintenance: its policies name
  # tables the migrations create, and no migration names the role.
  @kwsearch_feed_sql [
    """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'kwsearch_feed') THEN
        CREATE ROLE kwsearch_feed NOINHERIT LOGIN CONNECTION LIMIT 4;
      END IF;
    END
    $$;
    """,
    "ALTER ROLE kwsearch_feed SET statement_timeout = '30s';",
    "GRANT USAGE ON SCHEMA public TO kwsearch_feed;",
    "GRANT SELECT ON keyword_feed, keyword_deletions, keyword_feed_horizon TO kwsearch_feed;",
    # Created when missing, never dropped and re-created: a boot-time DROP
    # would open a window where the reader sees no rows of a live feed.
    """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_policies WHERE schemaname = 'public'
                     AND tablename = 'keyword_feed' AND policyname = 'kwsearch_feed_read') THEN
        CREATE POLICY kwsearch_feed_read ON keyword_feed FOR SELECT TO kwsearch_feed USING (true);
      END IF;
      IF NOT EXISTS (SELECT FROM pg_policies WHERE schemaname = 'public'
                     AND tablename = 'keyword_deletions' AND policyname = 'kwsearch_feed_read') THEN
        CREATE POLICY kwsearch_feed_read ON keyword_deletions FOR SELECT TO kwsearch_feed USING (true);
      END IF;
    END
    $$;
    """
  ]

  @doc """
  Idempotent cluster bootstrap. Run BEFORE `migrate/0`.

  Creates the `engram_app` role and configures DEFAULT PRIVILEGES so
  the connecting role's future objects auto-grant CRUD on tables +
  SELECT/USAGE on sequences to `engram_app`. Existing objects are
  granted explicitly by the baseline migration's structure.sql dump.

  Does the same for `engram_maintenance`, the cross-tenant maintenance
  credential, and additionally grants it on existing objects (it
  postdates the baseline).

  Requires the connecting role to have CREATEROLE + GRANT privileges.
  On AWS RDS this means the master user (`engram_admin`); locally /
  on FastRaid it's the cluster superuser.

  Safe to re-run: every statement is naturally idempotent (`IF NOT
  EXISTS` guard on role create, DEFAULT PRIVILEGES on the same target
  collapses, GRANT USAGE is no-op when already granted).
  """
  def prepare_database do
    _ = load_app()

    for repo <- repos() do
      # A sibling task may be migrating: wait on its locks, don't fail boot.
      :ok = use_migrator_session(repo)

      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          with_migration_lock(repo.config(), fn -> do_prepare_database(repo) end)
        end)
    end

    :ok
  end

  @doc """
  Runs `steps` once, by hand, on the owner credential (`bin/engram eval`,
  never `rpc`: a running node holds the app role). Same lock and session
  as `migrate/0`; returns `[{step name, result}]`. `opts` as
  `Engram.Release.BootStep.run_all/3`.
  """
  @spec run_owner_steps([Engram.Release.BootStep.t()], keyword()) :: [{String.t(), atom()}]
  def run_owner_steps(steps, opts \\ []) do
    _ = load_app()

    Enum.flat_map(repos(), fn repo ->
      :ok = use_migrator_session(repo)

      {:ok, results, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          with_migration_lock(repo.config(), fn ->
            Engram.Release.BootStep.run_all(repo, steps, opts)
          end)
        end)

      results
    end)
  end

  def migrate do
    _ = load_app()

    for repo <- repos() do
      :ok = use_migrator_session(repo)

      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          with_migration_lock(repo.config(), fn -> migrate_and_drop(repo) end)
        end)
    end
  end

  # The owner-run boot steps that must never fail boot run after the
  # migrations, on the same connection and lock (`Engram.Release.BootStep`).
  # This eval is the only place that holds the owner credential: nothing
  # owner-run is scheduled after boot.
  #
  # All of it runs holding the notes repack's lock
  # (`Engram.Release.NotesRepack.exclude_run/3`): while a repack holds it,
  # pending migrations fail this eval (DDL on `notes` would queue all notes
  # traffic behind the repack), and boot steps and the repack safety net wait
  # for a later boot. `pending?` is a seam for tests.
  @doc false
  def migrate_and_drop(repo, pending? \\ &pending_migrations?/1) do
    Engram.Release.NotesRepack.exclude_run(repo.config(), fn -> pending?.(repo) end, fn
      true ->
        migrated = Ecto.Migrator.run(repo, :up, all: true)
        _ = Engram.Release.BootStep.run_all(repo, boot_steps())
        # A notes repack that died uncleanly left FORCE RLS off, its trigger
        # or its half-built copy: clean them (we hold its lock).
        _ = Engram.Release.NotesRepack.ensure_forced(repo, held: true)
        _ = prepare_kwsearch_feed(repo)
        migrated

      false ->
        Logger.warning(
          "a notes repack is running; boot steps wait for a later boot",
          Metadata.with_category(:warning, :boot, migration: "notes_repack")
        )

        _ = prepare_kwsearch_feed(repo)
        []
    end)
  end

  defp pending_migrations?(repo),
    do: Enum.any?(Ecto.Migrator.migrations(repo), &match?({:down, _, _}, &1))

  @doc """
  The one ordered list of owner-run boot steps: release K's folder path hash
  drop, release L's `notes.path_*` expand steps, release P's contract, then
  release R5's `chunks` drop, then T2a's index contract.
  """
  @spec boot_steps() :: [Engram.Release.BootStep.t()]
  def boot_steps,
    do:
      [Engram.Release.FolderHashDrop.step() | Engram.Release.NotesPathExpand.steps()] ++
        [
          Engram.Release.NotesPathContract.step(),
          Engram.Release.ChunksContract.step(),
          Engram.Release.IndexContract.step()
        ]

  @doc """
  The `kwsearch_feed` role, its grants and its SELECT policies, when the
  kwsearch feed is written (`Engram.KeywordStore.feed?/0`);
  otherwise nothing (security F16). Runs after the migrations, every boot:
  idempotent, and the password is re-applied as a SCRAM verifier from
  KWSEARCH_FEED_DB_PASSWORD (F13). Public only so it can be tested.
  """
  @spec prepare_kwsearch_feed(module()) :: :ok | :skipped
  def prepare_kwsearch_feed(repo) do
    if Engram.KeywordStore.feed?() do
      # One transaction, so a boot sees all of it or none, and a short
      # lock_timeout: a policy DDL waiting behind an open index transaction
      # must fail this boot step, not queue every index commit behind it.
      {:ok, :ok} =
        repo.transaction(fn ->
          repo.query!("SET LOCAL lock_timeout = '5s'", [])
          Enum.each(@kwsearch_feed_sql, &repo.query!(&1, []))
          set_role_password(repo, "kwsearch_feed", "KWSEARCH_FEED_DB_PASSWORD")
        end)

      :ok
    else
      :skipped
    end
  end

  # Every web and worker task migrates on boot. Ecto's own migration lock
  # skips each `@disable_migration_lock` migration, which is every
  # CONCURRENTLY index build, so two tasks booting together ran the same
  # build and Postgres deadlocked them (#2128). One advisory lock, held by a
  # dedicated idle session around the whole run, makes the next migrator
  # wait and then find nothing pending.
  #
  # The waiter polls `pg_try_advisory_lock` instead of blocking in
  # `pg_advisory_lock`: a blocked statement holds a snapshot, and the
  # holder's CONCURRENTLY build waits on every open snapshot, so the two
  # would wait on each other forever with no deadlock error.
  #
  # `:max_lifetime` is dropped because the lock session sits idle: an idle
  # ping past the age would reconnect it and silently release the lock.
  @migration_lock_key 2_128_000_001

  @doc false
  @spec with_migration_lock(keyword(), (-> result), pos_integer()) :: result when result: term()
  def with_migration_lock(config, fun, retry_ms \\ 2_000) do
    with_lock_session(config, fn conn ->
      await_migration_lock(conn, retry_ms, true)
      fun.()
    end)
  end

  @doc false
  # Runs `fun` with a dedicated session (`lock_session/1`) for a session
  # advisory lock held across a run (`with_migration_lock/3`,
  # `NotesRepack.exclude_run/3`, `Workers.ReconcileKeywordIndex.with_lock/1`).
  # Closing it releases the lock even if `fun` raised.
  @spec with_lock_session(keyword(), (pid() -> result)) :: result when result: term()
  def with_lock_session(config, fun) do
    {:ok, conn} = lock_session(config)

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end

  @doc false
  # One dedicated session, linked to the caller. A lost backend (network
  # drop, RDS failover, pg_terminate_backend) has lost its advisory locks, so
  # the session never reconnects (`backoff_type: :stop`, `max_restarts: 0`):
  # the pool goes down and takes the linked holder with it, instead of the
  # holder running on unguarded beside a second run.
  @spec lock_session(keyword()) :: GenServer.on_start()
  def lock_session(config) do
    config
    |> Keyword.drop([:pool, :pool_size, :parameters, :max_lifetime, :backoff_type, :max_restarts])
    |> Keyword.merge(pool_size: 1, backoff_type: :stop, max_restarts: 0)
    |> Postgrex.start_link()
  end

  defp await_migration_lock(conn, retry_ms, first?) do
    case Postgrex.query!(conn, "SELECT pg_try_advisory_lock($1)", [@migration_lock_key]) do
      %{rows: [[true]]} ->
        :ok

      _ ->
        if first?,
          do:
            Logger.info(
              "another task is migrating; waiting for the migration lock",
              Metadata.with_category(:info, :boot, [])
            )

        Process.sleep(retry_ms)
        await_migration_lock(conn, retry_ms, false)
    end
  end

  # The app Repo's session timeouts (`RuntimeConfig.repo_parameters/1`) must
  # not reach the migrator: `lock_timeout` would fail a
  # `CREATE INDEX CONCURRENTLY` that is waiting out older transactions, and
  # leave an INVALID index behind. Its UTC session TimeZone must: a
  # `timestamp` -> `timestamptz` conversion reads `timestamp` values in it.
  # The migrator runs in its own `eval` before the app boots, so changing the
  # env here touches nothing else.
  defp use_migrator_session(repo) do
    Application.put_env(@app, repo, migrator_config(Application.get_env(@app, repo, [])))
  end

  @doc false
  @spec migrator_config(keyword()) :: keyword()
  def migrator_config(config),
    do: Keyword.put(config, :parameters, Engram.RuntimeConfig.repo_parameters(:base))

  @doc """
  Grant the platform `operator` role (the operator insights page) to the
  live account with `email`, from the release console:

      /app/bin/engram eval 'Engram.Release.grant_operator("you@example.com")'

  The ONLY way to grant it: no API, plug or changeset casts `role`
  (`Engram.Insights.OperatorRoleTest`). Only a `member` can be granted, so a
  self-host admin is never demoted by it. Logged in `role_change_log` with
  no actor (the console has no acting user). Returns `:ok` or
  `{:error, :not_found | {:role_is, role}}`.
  """
  @spec grant_operator(String.t()) :: :ok | {:error, term()}
  def grant_operator(email), do: change_platform_role(email, "member", "operator")

  @doc "Revoke the `operator` role (back to `member`). Logged like a grant."
  @spec revoke_operator(String.t()) :: :ok | {:error, term()}
  def revoke_operator(email), do: change_platform_role(email, "operator", "member")

  defp change_platform_role(email, from, to) do
    _ = load_app()
    action = if to == "operator", do: "grant_operator", else: "revoke_operator"

    {:ok, result, _} =
      Ecto.Migrator.with_repo(Engram.Repo, fn repo ->
        repo.transaction(fn -> set_platform_role(repo, email, from, to, action) end)
      end)

    case result do
      {:ok, user_id} ->
        Logger.info(
          "#{action} user_id=#{user_id}",
          Metadata.with_category(:info, :lifecycle, [])
        )

      {:error, _} = error ->
        error
    end
  end

  defp set_platform_role(repo, email, from, to, action) do
    user =
      from(u in Engram.Accounts.User, where: is_nil(u.deleted_at), lock: "FOR UPDATE")
      |> Engram.Accounts.where_email(email)
      |> repo.one()

    cond do
      is_nil(user) ->
        repo.rollback(:not_found)

      user.role != from ->
        repo.rollback({:role_is, user.role})

      true ->
        repo.update!(Ecto.Changeset.change(user, role: to))

        repo.insert!(%Engram.Insights.RoleChange{
          target_user_id: user.id,
          action: action,
          scope: "platform"
        })

        user.id
    end
  end

  def rollback(repo, version) do
    _ = load_app()
    :ok = use_migrator_session(repo)
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  One-shot, self-guarded baseline reset for the PG18 + UUIDv7 cutover.

  Background: the PG18/uuidv7 rework (#524) is a wreck-and-recreate baseline,
  not a data migration — the uuid schema only materialises by replaying
  `structure.sql` on an EMPTY schema. Prod's RDS was upgraded PG17→PG18
  *in-place* (engram-infra #476, `apply_immediately`) instead of taint+recreate,
  so it kept its legacy integer-PK tables while the baseline migration stayed
  marked applied. The app then crash-loops loading integer ids as `Ecto.UUID`
  (see `docs/context/pg18-uuidv7-prod-crashloop-2026-06-11.md`).

  This drops and rebuilds the schema so the uuid baseline replays. Guarded two
  ways so it can NEVER wipe a healthy DB:

    1. The entrypoint only invokes it when `ENGRAM_DB_RESET_BASELINE=true`.
    2. Self-disabling: it inspects `terms_versions.id`'s column type and no-ops
       unless that type is a legacy integer. Once the schema is uuid (or the
       table is absent), this returns `:ok` having touched nothing.

  One-shot baseline reset. Destroys all data, but self-disables
  (no-op) unless the schema is in the legacy integer-PK state. Runs as the connecting master role
  (`engram_admin` on RDS), which owns `public`, so `DROP SCHEMA` succeeds.
  After the reset, the DB state equals a fresh-DB state — exactly what CI
  builds and validates green on every push.
  """
  def reset_baseline do
    _ = load_app()

    for repo <- repos() do
      # It replays every migration when it fires: same session as migrate/0.
      :ok = use_migrator_session(repo)

      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          with_migration_lock(repo.config(), fn -> do_reset_baseline(repo) end)
        end)
    end

    :ok
  end

  defp do_reset_baseline(repo) do
    if legacy_integer_pk?(repo) do
      Logger.warning(
        "[reset_baseline] legacy integer-PK schema detected — dropping public " <>
          "and replaying the uuid baseline (PG18/uuidv7 cutover)",
        Metadata.with_category(:warning, :boot, [])
      )

      repo.query!("DROP SCHEMA public CASCADE", [])
      repo.query!("CREATE SCHEMA public", [])
      # Restore the schema grants a fresh cluster would have, so the subsequent
      # prepare_database + baseline GRANTs resolve as on a first deploy.
      repo.query!("GRANT ALL ON SCHEMA public TO CURRENT_USER", [])
      repo.query!("GRANT ALL ON SCHEMA public TO public", [])

      do_prepare_database(repo)
      _ = Ecto.Migrator.run(repo, :up, all: true)

      Logger.warning(
        "[reset_baseline] schema rebuilt from structure.sql (uuid PKs)",
        Metadata.with_category(:warning, :boot, [])
      )
    else
      Logger.info(
        "[reset_baseline] schema is not in the legacy integer-PK state — no-op " <>
          "(safe to leave ENGRAM_DB_RESET_BASELINE set)",
        Metadata.with_category(:info, :boot, [])
      )
    end

    :ok
  end

  @doc """
  True when `table`'s `id` column is a legacy integer type — i.e. the broken
  pre-cutover state `reset_baseline/0` heals. False for a uuid `id` (healthy)
  or an absent table (fresh DB, baseline will create it). Public for testing.
  """
  def legacy_integer_pk?(repo, table \\ "terms_versions") do
    %Postgrex.Result{rows: rows} =
      repo.query!(
        """
        SELECT data_type
        FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = $1 AND column_name = 'id'
        """,
        [table]
      )

    case rows do
      [["uuid"]] -> false
      [[_integer_type]] -> true
      [] -> false
    end
  end

  @doc """
  Fail-loud schema-baseline guard. Invoked from `entrypoint.sh` AFTER
  `migrate/0` and BEFORE the app server boots.

  If a database silently kept its legacy integer-PK shape — an in-place engine
  upgrade that preserved data and skipped the wreck-and-recreate baseline replay
  (the 2026-06-11 PG18/uuidv7 incident) — this raises so the deploy fails at the
  migrate step with a one-line diagnosis, instead of the app crash-looping on a
  cryptic `cannot load 1 as type Ecto.UUID` error during `Legal.Seeder`.

  No-op (`:ok`) on a healthy uuid schema (including right after a successful
  `reset_baseline/0`, which heals the state first) or an absent sentinel table.
  """
  def verify_schema_baseline do
    _ = load_app()

    for repo <- repos() do
      :ok = use_migrator_session(repo)
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &verify_schema_baseline!/1)
    end

    :ok
  end

  @doc """
  Raises when `table`'s `id` is a legacy integer PK (the drift `reset_baseline/0`
  heals), otherwise returns `:ok`. `table` defaults to the `terms_versions`
  sentinel. Public for testing.
  """
  def verify_schema_baseline!(repo, table \\ "terms_versions") do
    if legacy_integer_pk?(repo, table) do
      raise """
      Schema baseline check FAILED: `#{table}.id` is a legacy integer column, but \
      the code expects a uuid PK (PG18/uuidv7 baseline). This database predates the \
      uuidv7 cutover and was never wiped/recreated — an in-place engine upgrade \
      preserves data and silently skips the baseline replay (the 2026-06-11 incident).

      Remedy: deploy once with ENGRAM_DB_RESET_BASELINE=true (DESTROYS ALL DATA, \
      replays the uuid baseline), or write an ALTER ... TYPE uuid data migration if \
      the data must be kept.

      See docs/context/pg18-uuidv7-prod-crashloop-2026-06-11.md\
      """
    end

    :ok
  end

  # Every statement here that an event trigger logs (GRANT on a schema or
  # table, ALTER DEFAULT PRIVILEGES) is listed in
  # ci/rollback-compat/boot-ddl.txt: rollback-compat subtracts it from NEW's
  # boot DDL as the per-boot baseline. ReleaseTest checks the two agree.
  @doc false
  def do_prepare_database(repo) do
    repo.query!(@create_engram_app_role_sql, [])
    set_engram_app_password(repo)
    repo.query!(@grant_schema_usage_sql, [])
    repo.query!(@default_priv_tables_sql, [])
    repo.query!(@default_priv_sequences_sql, [])

    Enum.each(@engram_analytics_owner_sql, &repo.query!(&1, []))
    revoke_app_schema_create(repo)

    repo.query!(@create_engram_maintenance_role_sql, [])
    set_engram_maintenance_password(repo)
    Enum.each(@engram_maintenance_grants_sql, &repo.query!(&1, []))

    set_engram_metrics_ro_password(repo)

    Enum.each(@engram_key_lookup_sql, &repo.query!(&1, []))
    Enum.each(@engram_sub_lookup_sql, &repo.query!(&1, []))
    :ok
  end

  # Revokes, then checks: an error line (it pages) names what is left. Neither
  # step fails boot, since the app itself works the same with the extra right.
  # Public only so it can be tested as another role; not an API.
  @doc false
  def revoke_app_schema_create(repo) do
    Enum.each([@revoke_app_schema_create_sql, @revoke_app_database_create_sql], fn sql ->
      with {:error, error} <- repo.query(sql, []) do
        Logger.error(
          "could not revoke a create right from engram_app: #{Exception.message(error)}",
          Metadata.with_category(:error, :boot, [])
        )
      end
    end)

    case repo.query(@app_create_left_sql, []) do
      {:ok, %{rows: [[[_ | _] = left]]}} ->
        Logger.error(
          "engram_app can still create objects (#{Enum.join(left, ", ")}); revoke it as the owner",
          Metadata.with_category(:error, :boot, [])
        )

      {:ok, _none_or_skipped} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "could not check engram_app's create rights: #{Exception.message(error)}",
          Metadata.with_category(:warning, :boot, [])
        )
    end

    :ok
  end

  # `ALTER ROLE engram_app PASSWORD`, from ENGRAM_APP_DB_PASSWORD.
  # Public only so it can be tested against a real connection; not an API.
  #
  # Unset is the normal case and a no-op: self-host, dev and CI all connect as
  # the owner and never need `engram_app` to log in. Only a deployment doing
  # privilege separation sets it.
  #
  # ## Why this lives in the boot path
  #
  # It has to run somewhere with CREATEROLE against the database, and on AWS
  # that is a shorter list than it looks. RDS is `publicly_accessible = false`
  # in private subnets, the VPC has no NAT, and the CI runners are self-hosted
  # in a homelab — so no Terraform provider has a TCP path to port 5432, and
  # every DB role here has historically been created by hand through the SSM
  # bastion (`engram_metrics_ro`, `engram_audit_ro`). The app container is
  # already inside the VPC, already holds a CREATEROLE credential, and already
  # runs `CREATE ROLE engram_app` three lines up. Putting the password beside
  # the role creation deletes a manual step rather than adding a mechanism.
  #
  # The old comment on @create_engram_app_role_sql said "PASSWORD intentionally
  # absent — privilege separation is a separate concern wired via DATABASE_URL
  # itself". True while nothing set a password; it left the password as the one
  # piece of the cutover with no owner, and it stalled #1649.
  #
  # ## Why it sends a SCRAM VERIFIER rather than the password
  #
  # `ALTER ROLE ... PASSWORD` is utility DDL and accepts no bind parameter, so
  # whatever it is given becomes part of the statement TEXT. That matters here
  # because `pg_stat_statements` does not normalise utility statements — it
  # stores them verbatim — and `engram_metrics_ro` holds `pg_monitor`, which
  # can read it. Sending the plaintext would hand the app's database password
  # to the metrics exporter role.
  #
  # Postgres accepts a pre-computed RFC 5802 verifier and stores it unchanged,
  # which is precisely what that format is for. So the plaintext never leaves
  # this process; what lands in the statement log is the same hash already
  # sitting in `pg_authid`.
  #
  # (A `DO $$ ... EXECUTE format(..., $1) $$` block does NOT solve this: `$1`
  # inside a dollar-quoted body is literal text, not a placeholder, and
  # Postgrex rejects the call with "parameters must be of length 0".)
  #
  # ## Why ALTER every boot rather than only on create
  #
  # Rotation. Setting it only inside the `IF NOT EXISTS` branch would mean a
  # rotated secret never reaches Postgres and the app locks itself out at the
  # next task replacement, with the symptom arriving hours later. A fresh salt
  # each boot makes the verifier differ every time, which is harmless — the
  # password it encodes is what has to stay stable.
  @doc false
  def set_engram_app_password(repo),
    do: set_role_password(repo, "engram_app", "ENGRAM_APP_DB_PASSWORD")

  # `ALTER ROLE engram_maintenance PASSWORD`, from ENGRAM_MAINTENANCE_DB_PASSWORD.
  # Everything above applies unchanged; only the role and the variable differ.
  # Unset everywhere except a SaaS deployment that sets MAINTENANCE_DATABASE_URL.
  @doc false
  def set_engram_maintenance_password(repo),
    do: set_role_password(repo, "engram_maintenance", "ENGRAM_MAINTENANCE_DB_PASSWORD")

  # `ALTER ROLE engram_metrics_ro PASSWORD`, from ENGRAM_METRICS_DB_PASSWORD.
  # Same mechanism; it makes the Alloy pg_stat_statements DSN (METRICS_DB_URL)
  # rotatable with one SOPS change plus a deploy instead of a bastion session.
  #
  # Unlike the two roles above, the app does not CREATE this one: it was made
  # by hand through the SSM bastion in prod (pg_monitor and the `extensions`
  # schema grant live there). Staging, dev and self-host have no such role, so
  # when the variable is set but the role is missing this logs and skips
  # rather than crashing the boot on `role does not exist`.
  @doc false
  def set_engram_metrics_ro_password(repo),
    do:
      set_role_password(repo, "engram_metrics_ro", "ENGRAM_METRICS_DB_PASSWORD", :skip_if_missing)

  # `role` and `env_var` are compile-time literals from the wrappers above,
  # never input; the password itself only ever reaches Postgres as a verifier.
  # `missing` is :alter (the role is created earlier in this boot) or
  # :skip_if_missing (the role is provisioned outside the app).
  defp set_role_password(repo, role, env_var, missing \\ :alter) do
    case System.get_env(env_var) do
      nil ->
        :ok

      "" ->
        # Same meaning as unset. An empty ECS/SOPS value must never become
        # `PASSWORD ''`, which is a role anyone can authenticate as while
        # looking like a successful rotation.
        :ok

      password ->
        if missing == :skip_if_missing and not role_exists?(repo, role) do
          Logger.warning(
            "#{env_var} is set but role #{role} does not exist; password not applied",
            Metadata.with_category(:warning, :boot, [])
          )
        else
          apply_role_password(repo, role, env_var, password, missing)
        end

        :ok
    end
  end

  # :alter raises, so boot still fails on a role the app needs. A role
  # provisioned outside the app (:skip_if_missing) is optional to boot: a
  # failed ALTER (say the master lacks ADMIN OPTION on a role someone else
  # re-created) must not crash-loop every task over a metrics scrape.
  defp apply_role_password(repo, role, env_var, password, missing) do
    case alter_role_password(repo, role, password) do
      :ok ->
        Logger.info(
          "#{role} password applied from #{env_var}",
          Metadata.with_category(:info, :boot, [])
        )

      {:error, reason} ->
        message = "#{role} password from #{env_var} not applied: #{reason}"

        if missing == :alter, do: raise(message)

        Logger.warning(message, Metadata.with_category(:warning, :boot, []))
    end
  end

  # Postgrex.Error's own message embeds the statement, and so the verifier:
  # only Metadata.safe_reason/1 (severity, SQLSTATE, name) leaves here. The
  # caller raises outside this rescue so nothing of the original travels with
  # it. `log: false` keeps Ecto's query log off the statement.
  defp alter_role_password(repo, role, password) do
    repo.query!("ALTER ROLE #{role} PASSWORD '#{scram_verifier(password)}'", [], log: false)
    :ok
  rescue
    e in Postgrex.Error -> {:error, Metadata.safe_reason(e)}
  end

  defp role_exists?(repo, role) do
    %{rows: [[exists?]]} =
      repo.query!("SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = $1)", [role])

    exists?
  end

  # RFC 5802 / RFC 7677 SCRAM-SHA-256 verifier, in the on-disk shape Postgres
  # writes to `pg_authid.rolpassword`:
  #
  #     SCRAM-SHA-256$<iterations>:<b64 salt>$<b64 StoredKey>:<b64 ServerKey>
  #
  # 4096 iterations and a 16-byte salt match Postgres' own defaults
  # (`scram_sha_256_build_secret`), so a role configured here is
  # indistinguishable from one configured with a plain `PASSWORD 'x'`.
  #
  # The verifier is interpolated rather than bound, which is safe here and
  # nowhere else: every byte of it is base64 or punctuation from THIS function,
  # never from the password, so there is no input that can close the quote.
  @scram_iterations 4096
  @scram_salt_bytes 16

  # Public only so a test can prove a real login succeeds against it; the
  # `ALTER ROLE` wrapper above is trivially correct, this is the part that can
  # be subtly and silently wrong.
  @doc false
  def scram_verifier(password, salt \\ :crypto.strong_rand_bytes(@scram_salt_bytes)) do
    salted =
      :crypto.pbkdf2_hmac(:sha256, password, salt, @scram_iterations, 32)

    stored_key = :crypto.hash(:sha256, :crypto.mac(:hmac, :sha256, salted, "Client Key"))
    server_key = :crypto.mac(:hmac, :sha256, salted, "Server Key")

    "SCRAM-SHA-256$#{@scram_iterations}:#{Base.encode64(salt)}$" <>
      "#{Base.encode64(stored_key)}:#{Base.encode64(server_key)}"
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
