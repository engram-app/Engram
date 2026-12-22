defmodule Engram.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  # Compile-time, because `Mix` is not available at runtime in a release. Used
  # to keep boot-time operator warnings out of dev and test, where a plaintext
  # canonical URL is normal and correct.
  @release_build? Mix.env() == :prod

  @impl true
  def start(_type, _args) do
    Engram.Crypto.Config.validate!()
    verify_spa_integrity!()
    warn_if_refresh_cookie_insecure()
    warn_if_split_fleet_unclustered()
    install_log_redaction_filter()
    :ok = Engram.Logger.ShipFilter.maybe_install()
    # Sentry logger handler must attach AFTER the redaction filter so
    # error logs sent to Sentry have already had secrets scrubbed by
    # EngramWeb.RedactFilter. No-op when :sentry has no DSN configured.
    attach_sentry_logger_handler()
    EngramWeb.RequestLogger.attach()
    EngramWeb.RequestExceptionLogger.attach()
    EngramWeb.EgressMeter.attach()
    Engram.Telemetry.ObanDiscardHandler.attach()
    Engram.Telemetry.ObanPluginErrorHandler.attach()
    :ok = Engram.Rebuild.attach()
    Engram.Telemetry.Heartbeat.log_boot_notice()
    Engram.TLS.log_status()
    log_aws_credentials()
    Engram.Workers.EmbedNote.CrashGuard.init()

    if Engram.Observability.Otel.enabled?(), do: Engram.Observability.Otel.attach_handlers()

    children = children(Engram.Jobs.oban_config(Application.fetch_env!(:engram, Oban)))

    opts = [strategy: :one_for_one, name: Engram.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        maybe_seed_legal()
        maybe_warm_lang_models()
        maybe_enqueue_analytics_partitions()
        {:ok, pid}

      other ->
        other
    end
  end

  # One partition-creation run per boot (unique per day), so a fresh release
  # tops up the months ahead without waiting for the daily cron. Best effort:
  # it must never stop the boot, and the cron is the backstop.
  defp maybe_enqueue_analytics_partitions do
    if Application.get_env(:engram, :analytics_partitions_on_boot, true) do
      case Oban.insert(Engram.Workers.AnalyticsPartitions.new(%{})) do
        {:ok, _job} -> :ok
        {:error, reason} -> log_analytics_partitions_enqueue_failure(inspect(reason))
      end
    end

    :ok
  rescue
    e -> log_analytics_partitions_enqueue_failure(Exception.message(e))
  end

  defp log_analytics_partitions_enqueue_failure(why) do
    require Logger
    Logger.warning("analytics_partitions boot enqueue failed: #{why}")
    :ok
  end

  # Pull the language n-gram models into the NIF's process-global cache at boot.
  # They are loaded lazily on first detection and then shared by every caller on
  # the node, so without this the first note indexed after a deploy pays a ~55 MB
  # load on a DirtyCpu scheduler while a user waits on their sync.
  #
  # Runs async and unlinked on purpose: the load depends on nothing in the
  # supervision tree, and doing it inline would hold start/2 — and therefore the
  # Endpoint and the ECS health check, behind pure CPU work. The task is
  # unlinked, so a failure there cannot crash the boot.
  defp maybe_warm_lang_models do
    # The spawned pid is deliberately dropped: nothing waits on the warmup and
    # nothing supervises it (see above), so there is no handle worth keeping.
    _ =
      if Application.get_env(:engram, :warm_lang_models, true) do
        {:ok, _pid} = Task.start(&Engram.KeywordIndex.LangDetect.warmup/0)
      end

    :ok
  end

  # Seed + verify terms_versions from the vendored manifest, then warm the
  # version cache. Skipped in :test (tests seed per-case). Fail-loud verify
  # runs in prod so a manifest/db drift halts boot instead of 409-ing signups.
  #
  # Also skipped in self-host (billing_enabled=false): the onboarding gate is
  # bypassed there, so seeding an unused legal table — and turning the vendored
  # manifest into a hard, fail-loud boot dependency — buys nothing. If a self-host
  # operator later enables billing, the seed runs on that boot.
  defp maybe_seed_legal do
    if Application.get_env(:engram, :seed_legal_on_boot, true) and
         Application.get_env(:engram, :billing_enabled, false) do
      Engram.Legal.Seeder.seed()
      Engram.Legal.Seeder.verify()
      Engram.Legal.VersionCache.invalidate_all()
    end
  end

  # T3-audit C2 — runs BootCanary.verify!/0 synchronously in a GenServer's
  # init/1, AFTER Engram.Repo has started (it queries `system_canaries`).
  # An init/1 raise → start_link returns {:error, _} → supervisor's
  # start_link fails → Application.start/2 fails → VM exits non-zero. True
  # fail-loud. The prior `Task.start_link` wiring returned {:ok, pid}
  # synchronously and lost the eventual raise to `:temporary`.
  defp boot_canary_guard do
    if Application.get_env(:engram, :boot_canary_enabled, true) do
      %{
        id: :engram_boot_canary_guard,
        start: {Engram.Crypto.BootCanaryGuard, :start_link, []},
        restart: :temporary
      }
    end
  end

  # The cross-tenant pool, started only where a second credential is
  # configured. `nil` is the common and correct case: self-host runs one pool
  # (see Engram.Repo.Maintenance), and nothing in :test sets the variable, so
  # the SQL sandbox only ever owns `Engram.Repo`.
  defp maintenance_repo_child do
    if Application.get_env(:engram, :maintenance_repo_enabled, false) do
      Engram.Repo.Maintenance
    end
  end

  # Mints and logs the self-host first-run setup token (Engram.Instance.SetupToken)
  # while no admin exists. Must start after Engram.Repo; runs synchronously during
  # startup (so the previous boot's token is rotated before requests are served),
  # returns :ignore, and rescues its own failures so it can never stop the boot. Disabled in :test for
  # the same sandbox reason as tenancy_guard below; tests call `mint/1` directly.
  defp setup_token_child do
    if Application.get_env(:engram, :setup_token_on_boot, true) do
      %{
        id: :engram_setup_token,
        start: {Engram.Instance.SetupToken, :start_link, []},
        restart: :temporary
      }
    end
  end

  # Asks Postgres whether this connection's role is actually subject to RLS,
  # and whether a maintenance pool exists to do the cross-tenant work if it is.
  # Must start after Engram.Repo — it runs a query.
  #
  # Disabled in :test, where a boot-time query would check out a connection
  # with no sandbox owner. `Engram.Repo.TenancyGuardTest` drives `enforced?/0`
  # directly instead, including under a dropped role, which is the part worth
  # covering.
  defp tenancy_guard do
    if Application.get_env(:engram, :tenancy_guard_enabled, true) do
      %{
        id: :engram_tenancy_guard,
        start: {Engram.Repo.TenancyGuard, :start_link, []},
        restart: :temporary
      }
    end
  end

  # Gated by config so test/dev (where vite serves the SPA separately,
  # no priv/static/app build to validate) don't have to maintain a fake
  # asset tree. runtime.exs enables it in :prod.
  defp verify_spa_integrity! do
    if Application.get_env(:engram, :spa_integrity_check_enabled, false) do
      Engram.SpaIntegrity.verify!()
    end
  end

  # `LocalAuthController` derives the refresh cookie's `Secure` attribute from
  # the canonical URL, which is the only operator-declared statement of how
  # users actually reach this deployment (`conn.scheme` is always `:http`
  # behind a TLS-terminating edge, which is what shipped the cookie without
  # `Secure` in the first place).
  #
  # The gap that leaves: `config/runtime.exs` wraps the whole `url:` block in
  # `if phx_hosts do`, so an operator who never sets `PHX_HOST` falls back to
  # the `config/config.exs` default of `http://localhost` and gets
  # `secure: false` — even if they are, in fact, behind Caddy or nginx doing
  # TLS. That is a supported shape, so this cannot fail closed without breaking
  # genuine plaintext LAN deployments. It CAN refuse to be silent about it.
  #
  # Read from application env rather than `EngramWeb.Endpoint.url/0`: the
  # endpoint is started further down in `children` and its persistent_term is
  # not warmed yet at this point in boot.
  #
  # Only fires where the cookie actually exists (local credentials, i.e.
  # self-host) and only in a release build, so dev and test stay quiet.
  defp warn_if_refresh_cookie_insecure do
    url = :engram |> Application.get_env(EngramWeb.Endpoint, []) |> Keyword.get(:url, [])
    scheme = Keyword.get(url, :scheme, "http")

    # Evaluated BEFORE the guard, not inside it: `@release_build?` is a
    # compile-time `false` in dev/test, so anything to the right of it in the
    # `and` chain is dead code there and dialyzer fails the build with
    # `loopback?/1 will never be called`. Hoisting the call keeps it reachable
    # in every MIX_ENV. It is one keyword lookup at boot, once.
    on_loopback? = loopback?(Keyword.get(url, :host, "localhost"))

    if @release_build? and Engram.Auth.supports_credentials?() and scheme != "https" and
         not on_loopback? do
      Logger.warning("""
      refresh_token cookie will be issued WITHOUT the Secure attribute.

      The canonical URL is #{scheme}://…, so Engram assumes it is reached over
      plaintext. If that is right (a LAN box with no TLS), nothing is wrong.

      If you are actually behind a TLS reverse proxy, this is a real exposure:
      a 30-day refresh token that a downgrade can replay over cleartext. The
      app cannot detect this on its own, because TLS terminates at your proxy
      and every request arrives here as plain HTTP.

      Fix: set PHX_HOST (and PHX_SCHEME=https if you do not want the prod
      default). See .env.example.
      """)
    end
  end

  # Declaring ENGRAM_NODE_ROLE at all means "this is a multi-node fleet". That
  # declaration is the trigger, NOT `queues: false`, and the difference is the
  # whole point: the node that can corrupt data here is the WORKER, which runs
  # every queue and would never trip a queues-are-disabled check.
  #
  # `Workers.CheckpointNote` refuses to run when a note has a live room, via
  # `CrdtRegistry.lookup/1` — a `:global` lookup. Unclustered, the worker cannot
  # see a room held on a web node, so the guard reads "no room" and it
  # checkpoints a note somebody has open, writing behind that room. Keying on
  # the declared role means a worker deployed without DNS_CLUSTER_QUERY warns
  # even though its own queue list is untouched.
  #
  # The `web` side is a quieter failure but still silent: nothing drains the
  # queues and `Oban.insert/1` keeps succeeding, so the only symptom is rows
  # piling up in a table nobody reads until search has been stale for days.
  #
  # An UNSET role never warns. A single node has no peer whose rooms it could
  # miss, so self-host stays quiet with no configuration — the same property
  # that makes the flag opt-out in the first place.
  #
  # Warn, never refuse: a legitimate cluster can form a beat after boot, and
  # halting would turn a recoverable misconfiguration into a crash loop. (A
  # malformed role DOES refuse, in runtime.exs — a typo is static and retrying
  # never fixes it.)
  defp warn_if_split_fleet_unclustered do
    role = Application.get_env(:engram, :node_role)

    if role && is_nil(Application.get_env(:engram, :dns_cluster_query)) do
      Logger.warning("""
      ENGRAM_NODE_ROLE=#{role} declares a multi-node fleet, but no cluster is
      configured (DNS_CLUSTER_QUERY is unset).

      On a worker: CheckpointNote cannot see a live CRDT room held on a web
      node, so it will checkpoint notes that are currently open and write
      behind that room.

      On a web node: nothing here drains the queues. Enqueues keep succeeding,
      so the backlog is invisible until search goes stale.

      Set DNS_CLUSTER_QUERY on EVERY node so they form one cluster. If you self-host
      a single node, UNSET ENGRAM_NODE_ROLE — the default runs every queue.
      """)
    end

    :ok
  end

  # A loopback canonical host is the documented `.env.example` quickstart
  # (`PHX_HOST=localhost`), and the cookie cannot cross a network to be
  # downgraded there. Warning on it would train operators to ignore the
  # warning in exactly the deployments where it IS real.
  # Deliberately NOT including 0.0.0.0: it is a bind address, not a reachable
  # canonical host, and treating it as loopback would silence the warning on a
  # misconfiguration rather than surface it.
  defp loopback?(host) when is_binary(host) do
    host = host |> String.trim() |> String.downcase() |> String.trim("[") |> String.trim("]")

    host in ["localhost", "::1"] or String.starts_with?(host, "127.")
  end

  defp loopback?(_), do: false

  defp install_log_redaction_filter do
    # Idempotent: removing a missing filter is a no-op error we ignore so
    # repeated boots (and ExUnit's per-suite restart) don't crash.
    _ = :logger.remove_primary_filter(:engram_redact)

    :ok =
      :logger.add_primary_filter(
        :engram_redact,
        {&Engram.Logger.RedactFilter.filter/2, []}
      )
  end

  # Attach Sentry's :logger handler. When :sentry has no DSN configured
  # (dev, test, self-host) the handler is a no-op — every report is
  # short-circuited before any network call, so attaching is safe everywhere.
  # Idempotent against ExUnit's per-suite restart for the same reason as the
  # redact filter above.
  #
  # Metadata allowlist controls cardinality on the Sentry side — every key
  # here is one that may appear on `Logger.error/2` calls we want surfaced
  # (paddle webhook, paddle reconcile, crypto rotation, request context).
  defp attach_sentry_logger_handler do
    _ = :logger.remove_handler(:engram_sentry)

    :ok =
      :logger.add_handler(:engram_sentry, Sentry.LoggerHandler, %{
        config: %{
          metadata: [
            :category,
            :drift_kind,
            :error_kind,
            :event_id,
            :event_type,
            :file,
            :function,
            :kind,
            :line,
            :module,
            :note_id,
            :paddle_price_id,
            :paddle_subscription_id,
            :queue,
            :reason,
            :reason_label,
            :request_id,
            :route,
            :status,
            :user_id,
            # Sync/CRDT errors are vault-scoped; without this a Sentry event for a
            # failed index checkpoint cannot say WHICH vault lost its snapshot.
            :vault_id,
            :worker
          ]
        }
      })
  end

  @doc false
  # The supervision tree, as a function of the Oban config so a test can
  # see what a queue-running node starts.
  def children(oban) do
    [
      EngramWeb.Telemetry,
      Engram.PromEx,
      # After PromEx: seeds the alerted counters at 0 once its handlers attach.
      Engram.PromEx.ZeroInit,
      Engram.Repo,
      # One connection of its own for the readiness probe (/api/health/deep),
      # so a drained request pool cannot fail it (see Engram.HealthProbe).
      Engram.HealthProbe,
      maintenance_repo_child(),
      boot_canary_guard(),
      tenancy_guard(),
      setup_token_child(),
      {DNSCluster, query: Application.get_env(:engram, :dns_cluster_query) || :ignore},
      # Cluster guard for envelope compression: format 0 until every node
      # reads format 1. Its persistent_term defaults to blocked, so writes
      # before it starts are format 0 (safe).
      Engram.Crypto.CompressionGate,
      # registry_size: 1 pins what prod already gets (the default is
      # ceil(schedulers / 4), 1 on our Fargate tasks). EngramWeb.MeteredSerializer
      # counts broadcast recipients assuming one partition: Registry.dispatch
      # calls the dispatcher once PER partition, so more partitions would
      # multiply the frame count. Cost: subscribe/unsubscribe contend on one
      # registry on many-core self-host boxes.
      {Phoenix.PubSub, name: Engram.PubSub, registry_size: 1},
      EngramWeb.Presence,
      Engram.Crypto.DekCache,
      # Subscribes to per-vault sync topics → after PubSub.
      Engram.Notes.NameIndex,
      # Bounds concurrent catch-up page builds. Absent, merged_changes_page
      # degrades open rather than failing, so ordering here is not critical.
      Engram.Sync.PageGate,
      # Same policy for whole-vault tree builds, one per vault.
      Engram.Notes.TreeGate,
      # Per-vault write queue so seq-lock waiters hold no pool connection.
      {PartitionSupervisor, child_spec: Engram.Vaults.SeqGate, name: Engram.Vaults.SeqGate},
      # Dedicated LISTEN/NOTIFY connection (Engram.Cache.Listener) so raw-SQL
      # writes (trigger -> pg_notify) evict caches on every node. It forwards
      # to Cache.Server by name, dropping messages while the server is down.
      pg_notifications_child(),
      # Central read-through cache (override, entitlement, gate, jwks, plan,
      # legal version, ...); subscribes to CacheSync (after PubSub) and gets
      # NOTIFY evictions from the listener above.
      Engram.Cache.Server,
      # Single-flight lock per jwks_uri (Engram.OAuth.Cimd.JwksCache): ten
      # token requests missing the same key on one node make one fetch.
      {Registry, keys: :unique, name: Engram.OAuth.Cimd.JwksCache.Flights},
      # Buffered analytics_events rows, flushed in one statement every 5s.
      # After Repo so the shutdown flush can still write; before Folds, whose
      # shutdown flush records into it.
      Engram.Analytics.EventLog.Buffer,
      # Counts behind throttled analytics events (calls per mcp_tool_called).
      Engram.Analytics.Folds,
      # Per-request origin counters, flushed in one statement every 30s. After
      # Repo so the shutdown flush can still write.
      Engram.Abuse.OriginStats.Buffer,
      # `client log budget exceeded`, summed per device per 10 minutes.
      Engram.Logs.BudgetDrops,
      rate_limiter_child(),
      # Walk cursors of the data-migration ledger passes (IdWindows); before
      # Oban, whose runner job uses them.
      Engram.Backfill.IdWindows,
      {Oban, oban},
      boot_sweep_child(oban),
      # Payload indexes for this boot's flag state, on every node; retries
      # in the background while Qdrant is down. Off in :test (Bypass suites).
      if(Application.get_env(:engram, :qdrant_boot_ensure, true),
        do: Engram.Vector.EnsureCollectionAtBoot
      ),
      clerk_strategy_child(),
      # Bounds concurrent inline unbind checkpoints (self-healing via monitors);
      # must start before any CRDT room can terminate and call unbind/3.
      Engram.Notes.CheckpointGate,
      # Per-node gate on server reads of format-3 attachments (slots per
      # segment, per-user read cap; self-healing via monitors).
      Engram.Attachments.InflateGate,
      # Owns the resident-room ETS table (#1152). Must start before any CRDT
      # room, since a drain-enabled room's timer touches it on init.
      Engram.Notes.CrdtRoomLru,
      Engram.Notes.FanoutPacer,
      # One DynamicSupervisor owns all live CRDT doc rooms. Rooms are
      # cluster-wide singletons via :global; this supervisor is the local
      # owner when a room is started on this node (see CrdtRegistry).
      {DynamicSupervisor, name: Engram.Notes.CrdtDocSupervisor, strategy: :one_for_one},
      # Short-lived tasks that must NOT be owned by the process that asked for
      # them. `crdt_doc_update` (#1493) is the reason it exists: a room is
      # bound to whichever process observes it, so applying a room-free write
      # from the channel would pin that room to the socket — exactly the
      # residency this frame removes. Running it here gives the room an
      # observer that dies immediately, and `async_nolink` keeps a crashing
      # apply from taking the channel (and its other rooms) with it.
      {Task.Supervisor, name: Engram.TaskSupervisor},
      # Bounds concurrent MCP markdown parses (dirty-CPU NIF). Its tasks run
      # under Engram.TaskSupervisor, so it starts after it.
      Engram.MCP.ParseGate,
      # Owns the keyword shadow compare's in-memory open records (ETS, TTL
      # sweep). Note reads look them up without calling it; with it down
      # they find no table and do nothing.
      Engram.KeywordStore.Shadow.Opens,
      # Bounds concurrent searches per user and per node: whole searches
      # (admission), and each Qdrant request inside one (Qdrant's search pool).
      {Engram.Search.Gate, kind: :admission},
      Engram.Search.Gate,
      # Bounds concurrent folder creates, which hold a connection each while
      # they queue on the vault row.
      Engram.Folders.CreateGate,
      {Engram.VaultTree.Gate, :walk},
      {Engram.VaultTree.Gate, :children},
      # Pyroscope continuous CPU profiler. Returns nil when GRAFANA_PYROSCOPE_URL
      # is unset (dev, test, self-host), and Enum.reject below filters it out.
      pyroscope_child(),
      # The reviewed flags file (Engram.ServiceConfig.Flags); only where a
      # source is configured. Its first load is async: until it lands, flag
      # keys read env (their DB rows are ignored); other keys are unaffected.
      service_flags_child(),
      EngramWeb.Endpoint
    ]
    |> Enum.reject(&is_nil/1)
  end

  # Longest wait of the boot sweep for the flags: past it, it runs without.
  @boot_sweep_flags_ms 120_000

  @doc """
  A one-off reconcile sweep at boot, on a node that runs queues. A deploy is
  when index versions change, so their rebuild starts then instead of on the
  next cron tick. nil on a web node (`queues: false`) and under Oban testing.
  """
  def boot_sweep_child(oban) do
    if oban[:queues] != false and is_nil(oban[:testing]),
      # `boot`, not `kick`: a deploy is where events get lost, so what the
      # boot sweep finds still counts as `missed` (ReconcileEmbeddings).
      do:
        {Task,
         fn ->
           # The flags reader starts after Oban and loads on its own time. A
           # sweep on the defaults would undo what a flag has stopped.
           _ = Engram.ServiceConfig.Flags.await_settled(@boot_sweep_flags_ms)
           _ = Engram.Workers.ReconcileEmbeddings.kick(%{"boot" => true})
           # Trash expiring before the next daily sweep, with no job yet.
           _ = Oban.insert(Engram.Workers.TrashPurge.new(%{}))
           # Only when the index versions changed: a rollback then
           # roll-forward self-heals; an ordinary deploy queues nothing.
           Engram.Workers.ReconcileEmbeddings.version_check_on_version_change(
             Engram.DataMigrations.IndexVersions.name()
           )
         end}
  end

  defp service_flags_child do
    if source = Application.get_env(:engram, :service_flags),
      do: {Engram.ServiceConfig.Flags, source}
  end

  defp clerk_strategy_child do
    if Application.get_env(:engram, :auth_provider) == :clerk &&
         Application.get_env(:engram, :clerk_jwks_url) do
      {Engram.Auth.ClerkStrategy, time_interval: 60_000, first_fetch_sync: true}
    end
  end

  # Continuous BEAM CPU profiler. Started only when the three SOPS-wired
  # env vars (GRAFANA_PYROSCOPE_URL/USERNAME + GRAFANA_AGENT_TOKEN) are
  # all present at runtime — see config/runtime.exs. Dev/test/self-host
  # leave them unset and the supervisor never sees the child.
  defp pyroscope_child do
    if Engram.Observability.Pyroscope.configured?() do
      Engram.Observability.Pyroscope
    end
  end

  # One LISTEN/NOTIFY connection per node for Engram.Cache's eviction
  # triggers. auto_reconnect reconnects after a blip; Engram.Cache.Listener
  # re-LISTENs on connect and has the cache server clear what it may have
  # missed while down.
  defp pg_notifications_child do
    opts =
      Keyword.merge(repo_connection_opts(),
        name: Engram.PgNotifications,
        auto_reconnect: true,
        sync_connect: false
      )

    {Engram.Cache.Listener, opts}
  end

  @doc false
  # Where Engram.Repo connects, for the side connections that must not share
  # its pool (the LISTEN connection, the readiness probe).
  def repo_connection_opts do
    Keyword.take(Engram.Repo.config(), [
      :hostname,
      :host,
      :port,
      :username,
      :password,
      :database,
      :ssl,
      :ssl_opts,
      :socket_options,
      :url
    ])
  end

  # Start the concrete limiter matching the configured backend. Both ETS backends
  # need only a clean_period. Same release artifact, runtime-selected — see
  # EngramWeb.RateLimiter.
  @doc false
  def rate_limiter_child do
    case EngramWeb.RateLimiter.backend() do
      :distributed_ets ->
        {EngramWeb.RateLimiter.DistributedETS, [clean_period: :timer.minutes(2)]}

      _ets ->
        {EngramWeb.RateLimiter.ETS, [clean_period: :timer.minutes(2)]}
    end
  end

  @impl true
  def prep_stop(state) do
    Engram.Drainer.mark_draining()

    # Only drain when actually clustered (SaaS prod). Peer disconnect happens
    # in stop/1 — AFTER the endpoint's socket/HTTP drain — so WS clients on
    # the dying node keep cross-node fan-out until they've reconnected away.
    if Application.get_env(:engram, :dns_cluster_query) do
      Engram.Drainer.drain()
    end

    state
  end

  @impl true
  def stop(_state) do
    # Runs after the supervision tree (endpoint included) has stopped: safe
    # to leave the cluster now, and survivors observe a clean nodedown
    # before the VM exits.
    if Application.get_env(:engram, :dns_cluster_query) do
      Engram.Drainer.disconnect_peers()
    end

    :ok
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    EngramWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # The prod canary for the ECS task-role move (engram-infra#65): which
  # credentials the AWS services this node uses actually sign with.
  defp log_aws_credentials do
    services =
      for {service, true} <- [
            s3: Engram.Storage.adapter() == Engram.Storage.S3,
            kms: Application.get_env(:engram, :key_provider) == Engram.Crypto.KeyProvider.AwsKms
          ],
          do: service

    if services != [], do: Engram.Aws.Credentials.log_status(services)
  end
end
