defmodule Engram.RuntimeConfig do
  @moduledoc """
  Pure decision helpers for `config/runtime.exs`.

  Boot-time config is awkward to test (it runs once, at release start, and
  mutates global app env). Keeping the *decisions* here — as pure functions
  over an injected `getenv` — lets the rules be unit-tested while `runtime.exs`
  stays a thin wiring layer. Mirrors `Engram.HostOrigins`, which `runtime.exs`
  already calls the same way.
  """

  # Every rate limiter that CI/E2E stacks are allowed to loosen, as
  # `{env var, application env key}`. runtime.exs walks this list, so adding a
  # limiter override is a one-line change here rather than another copy of the
  # case/log/apply block.
  #
  #   * RATE_LIMIT_AUTH_OVERRIDE      — auth limiter (EngramWeb.Plugs.RateLimit)
  #   * PRE_AUTH_RATE_LIMIT_OVERRIDE  — 401-loop defense in front of /api/notes,
  #     /api/search etc. (EngramWeb.Plugs.PreAuthRateLimit). test_77 bulk-sync
  #     pushes ~1000 notes through the default 600 req/60s bucket.
  #   * CRDT_MSG_RATE_LIMIT_OVERRIDE  — CrdtChannel per-message budget
  #   * CRDT_HS_RATE_LIMIT_OVERRIDE   — CrdtChannel handshake (STEP1/STEP2) budget
  #   * VAULT_CREATE_RATE_LIMIT_OVERRIDE — per-vault crdt_create burst
  #     (EngramWeb.SyncRateLimit.admit_vault_create/1)
  #   * CLIENT_LOG_LINE_BUDGET_OVERRIDE — /api/logs per-device line budget
  #
  # The e2e harness's compressed workload (rapid edits, resumed-device rejoins)
  # legitimately exceeds budgets a real single user wouldn't, and the release
  # build has no other runtime lever.
  @rate_limit_overrides [
    {"RATE_LIMIT_AUTH_OVERRIDE", :rate_limit_auth_override},
    {"PRE_AUTH_RATE_LIMIT_OVERRIDE", :pre_auth_rate_limit_override},
    {"CRDT_MSG_RATE_LIMIT_OVERRIDE", :crdt_msg_rate_limit_override},
    {"CRDT_HS_RATE_LIMIT_OVERRIDE", :crdt_hs_rate_limit_override},
    {"VAULT_CREATE_RATE_LIMIT_OVERRIDE", :vault_create_rate_limit_override},
    {"CLIENT_LOG_LINE_BUDGET_OVERRIDE", :client_log_line_budget_override}
  ]

  # DEV-ONLY master key, public in git. `mix phx.server` in :dev falls back to
  # it so a fresh clone boots with no env file; :prod refuses to boot with it.
  # Never use it for data you care about.
  @dev_encryption_master_key "uB2okhpf1lb6quoXIk+ZVIQDenCUnGnZuTb8IA/iZ4w="

  @doc """
  Whether a per-user DEK rotation may run. Only exactly `true`: a rotation
  that is interrupted loses data (#3198), so a typo or an empty value must
  leave it refused.
  """
  @spec dek_rotation_enabled?((String.t() -> String.t() | nil)) :: boolean()
  def dek_rotation_enabled?(getenv) when is_function(getenv, 1),
    do: getenv.("DEK_ROTATION_ENABLED") == "true"

  @doc """
  A comma-separated env value as a list: each entry trimmed, empty entries
  dropped, `nil` as `[]`. The one parser for every list-valued env var.
  """
  @spec csv_list(String.t() | nil) :: [String.t()]
  def csv_list(nil), do: []

  def csv_list(raw) when is_binary(raw),
    do: raw |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  @doc "The public, dev-only `ENCRYPTION_MASTER_KEY` (see `encryption_master_key/2`)."
  @spec dev_encryption_master_key() :: String.t()
  def dev_encryption_master_key, do: @dev_encryption_master_key

  @doc """
  The `ENCRYPTION_MASTER_KEY` value to use in `config_env`. Unset or empty in `:dev` falls
  back to the public dev key, so local dev needs no env file. `:prod` raises
  if it is given that dev key: it is in git, so it protects nothing.
  """
  @spec encryption_master_key(String.t() | nil, atom()) :: String.t() | nil
  def encryption_master_key(env_value, config_env) do
    case {env_value, config_env} do
      {key, :dev} when key in [nil, ""] ->
        @dev_encryption_master_key

      {key, :prod} when is_binary(key) ->
        if dev_encryption_master_key?(key) do
          raise "ENCRYPTION_MASTER_KEY is the public dev-only key from the Engram repo. " <>
                  "Generate a real one with `openssl rand -base64 32`."
        end

        key

      {key, _} ->
        key
    end
  end

  # Compare decoded bytes, not strings: base64 of 32 bytes leaves 2 unused bits
  # in the last char, and Base.decode64/1 (what Engram.Crypto.Config uses)
  # ignores them, so several spellings decode to this same key.
  defp dev_encryption_master_key?(key),
    do: Base.decode64(key) == Base.decode64(@dev_encryption_master_key)

  @doc """
  Whether Paddle billing (and the onboarding/Terms gate) is on.

  Clerk auth plus a PADDLE_API_KEY turns it on; self-host and staging (no
  `ENGRAM_SAAS_ONLY`) keep billing off when the key is unset. SaaS prod sets
  `ENGRAM_SAAS_ONLY=true`, and there a missing or blank key raises instead of
  silently disabling billing, per-plan embed models and the onboarding gate.
  """
  @spec billing_enabled((String.t() -> String.t() | nil), :clerk | :local) :: boolean()
  def billing_enabled(getenv, auth_provider) do
    key = getenv.("PADDLE_API_KEY")

    if auth_provider == :clerk and getenv.("ENGRAM_SAAS_ONLY") == "true" and blank?(key) do
      raise "ENGRAM_SAAS_ONLY=true with AUTH_PROVIDER=clerk requires a non-blank PADDLE_API_KEY; " <>
              "refusing to boot with billing silently disabled."
    end

    auth_provider == :clerk and key != nil
  end

  # Any of these set means a SaaS deploy, never a self-host install.
  @saas_vars ~w(CLERK_JWKS_URL CLERK_ISSUER CLERK_PUBLISHABLE_KEY CLERK_SECRET_KEY PADDLE_API_KEY)

  @doc """
  The auth provider from `AUTH_PROVIDER` (`local` or `clerk`).

  Unset means `:local`, so a self-host image boots with zero third-party
  config. In prod that default fails closed: if the environment looks like
  SaaS (`ENGRAM_SAAS_ONLY=true`, or any Clerk or Paddle variable), an unset
  provider raises instead of silently opening password registration and the
  admin plane over customer data. `ENGRAM_SAAS_ONLY=true` with `local` raises
  too.
  """
  @spec auth_provider((String.t() -> String.t() | nil), atom()) :: :local | :clerk
  def auth_provider(getenv, config_env) do
    saas_only? = getenv.("ENGRAM_SAAS_ONLY") == "true"

    case getenv.("AUTH_PROVIDER") do
      "clerk" ->
        :clerk

      "local" when saas_only? ->
        raise "AUTH_PROVIDER=local with ENGRAM_SAAS_ONLY=true; SaaS runs AUTH_PROVIDER=clerk."

      "local" ->
        :local

      nil ->
        if config_env == :prod and
             (saas_only? or Enum.any?(@saas_vars, &(not blank?(getenv.(&1))))) do
          raise "AUTH_PROVIDER is unset but this looks like a SaaS deploy (ENGRAM_SAAS_ONLY or " <>
                  "Clerk/Paddle variables are set); set AUTH_PROVIDER explicitly. Refusing to " <>
                  "boot in local password mode."
        end

        :local

      other ->
        raise "Invalid AUTH_PROVIDER=#{other}. Valid values: local, clerk"
    end
  end

  @doc """
  The Clerk `azp` (authorized party) allowlist from `CLERK_AUTHORIZED_PARTIES`
  (comma-separated origins). Empty means any origin of the Clerk instance is
  accepted (`Engram.Auth.ClerkToken`), which self-host Clerk users may rely
  on; SaaS prod (`ENGRAM_SAAS_ONLY=true`) refuses to boot with it empty.
  """
  @spec clerk_authorized_parties((String.t() -> String.t() | nil)) :: [String.t()]
  def clerk_authorized_parties(getenv) do
    parties =
      csv_list(getenv.("CLERK_AUTHORIZED_PARTIES"))

    if parties == [] and getenv.("ENGRAM_SAAS_ONLY") == "true" do
      raise "ENGRAM_SAAS_ONLY=true requires CLERK_AUTHORIZED_PARTIES (the app origins); an " <>
              "empty allowlist accepts Clerk tokens minted for any origin."
    end

    parties
  end

  defp blank?(nil), do: true
  defp blank?(v), do: String.trim(v) == ""

  @doc """
  The flags source (`Engram.ServiceConfig.Flags`, `docs/context/service-flags.md`):
  prod sets the AppConfig ids (`SERVICE_FLAGS_APPCONFIG_*` plus `AWS_REGION`),
  staging `SERVICE_FLAGS_FILE`, self-host neither (nil: no reader, DB overrides
  for every key). With the application id set, a missing id or region raises:
  booting without the flags would quietly put DB rows in charge.
  """
  @spec service_flags((String.t() -> String.t() | nil)) ::
          {:appconfig, %{atom() => String.t()}} | {:file, String.t()} | nil
  def service_flags(getenv) do
    app = getenv.("SERVICE_FLAGS_APPCONFIG_APPLICATION")
    file = getenv.("SERVICE_FLAGS_FILE")

    cond do
      not blank?(app) ->
        {:appconfig,
         %{
           application: app,
           environment: required!(getenv, "SERVICE_FLAGS_APPCONFIG_ENVIRONMENT"),
           profile: required!(getenv, "SERVICE_FLAGS_APPCONFIG_PROFILE"),
           region: required!(getenv, "AWS_REGION")
         }}

      not blank?(file) ->
        {:file, file}

      true ->
        nil
    end
  end

  defp required!(getenv, var) do
    value = getenv.(var)
    if blank?(value), do: raise("SERVICE_FLAGS_APPCONFIG_APPLICATION is set; #{var} is required")
    value
  end

  @doc """
  The keyword store config (roadmap P2 task 8), as `{key, value}` pairs for
  `config :engram`. Writes and reads are set apart. No variable
  stops the sparse store's writes; the `keyword_sparse_write` flag does
  (`Engram.KeywordStore.sparse_written?/0`):

    * nothing set: `[]`, the sparse store only (self-host, default SaaS);
    * `KEYWORD_FEED=on`: dual-write, also the kwsearch feed (`:keyword_feed`
      plus `:kwsearch`, which then needs `KWSEARCH_URL`, `KWSEARCH_TOKEN_KEYS`
      as `current` or `current,next` (security F14) and optionally
      `KWSEARCH_CA_PEM` (inline PEM, wins) or `KWSEARCH_CA_FILE`, `KWSEARCH_TIMEOUT_MS`, `KWSEARCH_FEED_MAX_AGE_H`
      (default 48, the F2 horizon Todd confirmed 2026-11-26),
      `KWSEARCH_SNAPSHOT_RETENTION_DAYS` (30), and `KEYWORD_SHADOW_RATE`
      (0 to 1, default 0) for the shadow compare);
    * `KEYWORD_READ=tantivy`: searches read kwsearch (falling back to the
      sparse store on a kwsearch error, see `Engram.KeywordStore`), and
      `KEYWORD_READ=sparse` (or unset) rolls reads back. On prod and staging
      the switch is normally the `keyword_read` flag, which wins over env.

  Raises on anything else, including the old `KEYWORD_STORE=tantivy` (it
  stopped sparse writes) and `KEYWORD_READ=tantivy` without the feed (an
  index nothing writes), so a typo cannot change what is written.
  """
  @spec keyword_store((String.t() -> String.t() | nil)) :: keyword()
  def keyword_store(getenv) do
    unless blank?(getenv.("KEYWORD_STORE")),
      do:
        raise(
          "KEYWORD_STORE is gone: set KEYWORD_FEED=on and KEYWORD_READ (keyword_sparse_write stops sparse writes)"
        )

    feed? =
      case getenv.("KEYWORD_FEED") do
        v when v in [nil, "", "off"] -> false
        "on" -> true
        other -> raise "KEYWORD_FEED must be on or off, got: #{inspect(other)}"
      end

    read =
      case getenv.("KEYWORD_READ") do
        v when v in [nil, "", "sparse"] ->
          :sparse

        "tantivy" when feed? ->
          :tantivy

        "tantivy" ->
          raise "KEYWORD_READ=tantivy needs KEYWORD_FEED=on"

        other ->
          raise "KEYWORD_READ must be sparse or tantivy, got: #{inspect(other)}"
      end

    if feed?,
      do: [
        keyword_feed: true,
        keyword_read: read,
        keyword_shadow_permille: shadow_permille(getenv.("KEYWORD_SHADOW_RATE")),
        kwsearch: kwsearch(getenv)
      ],
      else: []
  end

  # Floor for every raw HMAC secret read from env (256 bits).
  @min_secret_bytes 32

  @doc """
  `JWT_SECRET`, the HS256 key for internal JWTs. Raises when missing, empty,
  or under #{@min_secret_bytes} bytes: a short HMAC key is brute-forceable
  offline from any one token, and an empty one signs with no key at all.
  """
  @spec jwt_secret!(String.t() | nil) :: String.t()
  def jwt_secret!(secret) do
    case secret do
      secret when is_binary(secret) and byte_size(secret) >= @min_secret_bytes ->
        secret

      _ ->
        raise "environment variable JWT_SECRET must be set to #{@min_secret_bytes}+ bytes " <>
                "(openssl rand -base64 48)"
    end
  end

  @doc """
  `SECRET_KEY_BASE_PREVIOUS`, the old `SECRET_KEY_BASE` kept for 30 days
  after a rotation so checkout tokens a tab minted before it still bind
  (`Engram.Billing.CheckoutBinding`). Unset or empty is `nil` (staging,
  self-host, between rotations). Raises under #{@min_secret_bytes} bytes,
  a typo or placeholder. Not 64: the prod runbook mints SECRET_KEY_BASE
  with `+/=` stripped, so the old key is often a few bytes short of 64,
  and refusing it would crash boot mid-rotation.
  """
  @spec secret_key_base_previous!(String.t() | nil) :: String.t() | nil
  def secret_key_base_previous!(value) do
    case value do
      blank when blank in [nil, ""] ->
        nil

      short when byte_size(short) < @min_secret_bytes ->
        raise "SECRET_KEY_BASE_PREVIOUS must be #{@min_secret_bytes}+ bytes " <>
                "(the old SECRET_KEY_BASE)"

      previous ->
        previous
    end
  end

  # Share of searches whose keyword leg also runs on kwsearch, compared and
  # never served (P2 task 8), as per mille (the runtime override's type,
  # `:keyword_shadow_permille`). 0 (unset) is off.
  defp shadow_permille(raw) do
    case Float.parse(raw || "0") do
      {rate, ""} when rate >= 0 and rate <= 1 -> round(rate * 1000)
      _ -> raise "KEYWORD_SHADOW_RATE must be a number from 0 to 1, got: #{inspect(raw)}"
    end
  end

  # Same rules as kwsearch's `Keys::parse`: each key trimmed, one or two
  # (current, next), each at least 32 bytes. A short key is a typo or a
  # placeholder, and a third key cannot be told apart from a mistake.
  defp token_keys(raw) do
    keys = csv_list(raw)

    cond do
      keys == [] ->
        raise "KEYWORD_FEED=on needs KWSEARCH_TOKEN_KEYS"

      length(keys) > 2 ->
        raise "KWSEARCH_TOKEN_KEYS takes at most two keys (current,next)"

      Enum.any?(keys, &(byte_size(&1) < @min_secret_bytes)) ->
        raise "KWSEARCH_TOKEN_KEYS: every key needs #{@min_secret_bytes}+ bytes"

      true ->
        keys
    end
  end

  defp kwsearch(getenv) do
    keys = token_keys(getenv.("KWSEARCH_TOKEN_KEYS"))
    url = getenv.("KWSEARCH_URL")
    if blank?(url), do: raise("KEYWORD_FEED=on needs KWSEARCH_URL")
    int = fn var, default -> String.to_integer(getenv.(var) || default) end

    kwsearch_ca(getenv.("KWSEARCH_CA_PEM"), getenv.("KWSEARCH_CA_FILE")) ++
      [
        url: url,
        token_keys: keys,
        timeout_ms: int.("KWSEARCH_TIMEOUT_MS", "1000"),
        feed_max_age_h: int.("KWSEARCH_FEED_MAX_AGE_H", "48"),
        snapshot_retention_days: int.("KWSEARCH_SNAPSHOT_RETENTION_DAYS", "30")
      ] ++ breaker(getenv)
  end

  # Circuit breaker tuning, only when set: the defaults live in
  # `Engram.KeywordStore.Tantivy.Breaker`, one place.
  defp breaker(getenv) do
    for {key, var} <- [
          breaker_failures: "KWSEARCH_BREAKER_FAILURES",
          breaker_open_ms: "KWSEARCH_BREAKER_OPEN_MS"
        ],
        value = getenv.(var),
        not blank?(value),
        do: {key, String.to_integer(String.trim(value))}
  end

  # The CA the kwsearch listener must chain to: `KWSEARCH_CA_PEM` (inline
  # PEM, for a secret injected as env) wins over `KWSEARCH_CA_FILE` (a path).
  # An inline value with no certificate in it refuses to boot rather than
  # fail every search later.
  defp kwsearch_ca(pem, file) do
    if blank?(pem) do
      if blank?(file), do: [], else: [ca_file: file]
    else
      case for({:Certificate, der, _} <- :public_key.pem_decode(pem), do: der) do
        [] -> raise "KWSEARCH_CA_PEM holds no certificate"
        ders -> [cacerts: ders]
      end
    end
  end

  @doc """
  `ENVELOPE_COMPRESSION` -> `{:ok, boolean}` or `:unset` (#1872).

  The emergency kill switch for compress-then-encrypt: `false`/`0` returns new
  writes to format 0 on restart, no release needed. Anything unrecognised
  raises so a typo cannot silently leave the flag in the wrong state.
  """
  @spec envelope_compression((String.t() -> String.t() | nil)) :: {:ok, boolean()} | :unset
  def envelope_compression(getenv) do
    case getenv.("ENVELOPE_COMPRESSION") do
      nil -> :unset
      v when v in ~w(true 1) -> {:ok, true}
      v when v in ~w(false 0) -> {:ok, false}
      other -> raise "ENVELOPE_COMPRESSION must be true/1 or false/0, got: #{inspect(other)}"
    end
  end

  @doc """
  Bandit `http_options` for response compression, from `ENGRAM_SAAS_ONLY`.

  SaaS serves only the api/mcp hosts, all behind Cloudflare, which compresses
  at the edge, so compressing at the origin is CPU spent for nothing
  (`:zlib.gzip/1` was 9% of web CPU in the 2026-10-17 prod profile). Self-host
  has no edge and keeps compressing, but prefers deflate at level 1: Bandit's
  gzip has no level knob, and level 1 halves the CPU for ~11% more bytes
  (bench/vault_tree_compression.exs).
  """
  @spec http_compression((String.t() -> String.t() | nil)) :: keyword()
  def http_compression(getenv) do
    if getenv.("ENGRAM_SAAS_ONLY") == "true" do
      [compress: false]
    else
      [compress: true, response_encodings: ~w(deflate gzip x-gzip), deflate_options: [level: 1]]
    end
  end

  @doc """
  The `{env var, application env key}` pairs for every CI-gated rate-limit
  override. See `ci_gated_int_override/2` for the gating rule.
  """
  @spec rate_limit_overrides() :: [{String.t(), atom()}]
  def rate_limit_overrides, do: @rate_limit_overrides

  # CI/E2E-only levers for the CRDT room drain (#1152), under the SAME CI=true
  # gate as the rate-limit overrides above.
  #
  # The drain is ON everywhere by default (`CrdtCheckpointTimer`), so these are
  # NOT how production gets a value — they are CI-gated and a task definition
  # setting them is a silent no-op. They exist so a CI stack can shorten the
  # window to something a test can observe, proving a real Obsidian client
  # survives rooms being released out from under it mid-session: re-spin, no
  # lost edits, rename/delete still propagating. Every unit and channel test
  # otherwise stands a test process in for the plugin.
  #
  # Nested config keys (module + key) rather than the flat app-env keys the
  # rate-limit overrides use, since both settings live under their module.
  # NOTE the sweep interval is here for a reason: it defaults to 30s, and most
  # e2e tests finish well inside that. Setting only `max_resident` would arm the
  # LRU and never fire it — the suite would look like it covered eviction while
  # covering nothing.
  @drain_overrides [
    {"CRDT_IDLE_EXIT_MS", {Engram.Notes.CrdtCheckpointTimer, :idle_exit_ms}},
    {"CRDT_MAX_RESIDENT_ROOMS", {Engram.Notes.CrdtRoomLru, :max_resident}},
    {"CRDT_LRU_SWEEP_MS", {Engram.Notes.CrdtRoomLru, :sweep_interval_ms}}
  ]

  @doc """
  The `{env var, {module, key}}` pairs for the CI-gated CRDT room-drain levers.

  `config/runtime.exs` ITERATES this list — it is the single definition of the
  three levers, not a mirror of them. That matters: an earlier version wrote all
  three out longhand in `runtime.exs` and never read this list, so the test
  covering it asserted a constant against itself while a typo in the real
  env-var string passed clean.

  See the attribute above for why the levers exist, and `ci_gated_int_override/2`
  for the gating rule.
  """
  @spec drain_overrides() :: [{String.t(), {module(), atom()}}]
  def drain_overrides, do: @drain_overrides

  @doc """
  Whether `client_logs` stores every client line (true) or only what
  `Engram.Logs.PersistPolicy` keeps (false).

    * CI (`CI=true`): true. The e2e log oracle asserts on info lines.
    * Self-host (`billing_enabled` false): true. There is no Loki or
      CloudWatch, so `client_logs` is the only copy of any client line, and a
      single install's volume is not the fleet-wide cost the filter exists for.
      An upgrade changes nothing for a self-hoster.
    * SaaS: false. Warn/error are also in Loki; plain info had no prod reader.
  """
  @spec client_logs_persist_all?((String.t() -> String.t() | nil), boolean()) :: boolean()
  def client_logs_persist_all?(getenv, billing_enabled) when is_function(getenv, 1),
    do: getenv.("CI") == "true" or not billing_enabled

  @doc """
  Decides whether an integer rate-limit override env var should be applied.

  These overrides exist only to stop CI/E2E stacks from 429-ing themselves; they
  must never weaken a limiter in production. Production task definitions never
  set `CI=true`, so gating on it makes a stray override (e.g. copy-pasted from a
  CI compose file into a prod task def) inert.

    * `{:ok, integer}`  — present and `CI=true`: apply it.
    * `{:ignored, raw}` — present but not in CI: do NOT apply; the caller logs.
    * `:none`           — absent or blank.

  `getenv` is a `(String.t() -> String.t() | nil)` (e.g. `&System.get_env/1`).
  """
  @spec ci_gated_int_override((String.t() -> String.t() | nil), String.t()) ::
          {:ok, integer()} | {:ignored, String.t()} | :none
  def ci_gated_int_override(getenv, var) when is_function(getenv, 1) and is_binary(var) do
    case getenv.(var) do
      nil -> :none
      "" -> :none
      raw -> if getenv.("CI") == "true", do: {:ok, String.to_integer(raw)}, else: {:ignored, raw}
    end
  end

  @doc """
  Guards against a saas deploy booting with permissive CORS / WebSocket origin
  checks.

  CORS + `check_origin` are only locked down when `PHX_HOST` is set; without it
  both fall back to allow-all. That permissive default is fine for self-host
  (single-tenant, same-origin), but a saas deploy (`AUTH_PROVIDER=clerk`) MUST
  have `PHX_HOST` — otherwise the multi-tenant API answers `Access-Control-
  Allow-Origin: *` and the socket accepts any Origin. Fail closed (refuse to
  boot) instead of silently open.

  `ci?` is `true` in CI/E2E stacks: the `e2e-clerk` stack legitimately runs
  Clerk auth on localhost without `PHX_HOST` (and needs the permissive WS
  default so the Obsidian `app://` origin isn't rejected), so the guard is
  skipped there. Production never sets `CI=true`, so prod protection is intact.

  Returns `:ok`, or raises when `auth_provider` is `:clerk`, `phx_hosts` is
  falsy, and `ci?` is `false`.
  """
  @spec validate_saas_origins!(atom(), term(), boolean()) :: :ok
  def validate_saas_origins!(_auth_provider, _phx_hosts, true = _ci?), do: :ok

  def validate_saas_origins!(:clerk, phx_hosts, _ci?) when phx_hosts in [nil, false] do
    raise "PHX_HOST is required when AUTH_PROVIDER=clerk (saas): without it, CORS " <>
            "and WebSocket origin checks fall back to permissive allow-all defaults."
  end

  def validate_saas_origins!(_auth_provider, _phx_hosts, _ci?), do: :ok

  @doc """
  Session settings for a Repo's connections, sent by Postgrex in the startup
  packet, so they cost no round trip per query.

    * `idle_in_transaction_session_timeout`: a transaction left open while the
      app does something else holds its row locks and stops vacuum from
      cleaning the rows it can see. Prod's server default is 24h; the app set
      nothing (2026-10-20 audit, P1-12). Postgres ends the session, and the
      pool reconnects.
    * `lock_timeout` (app pool only): a request waiting behind a lock fails in
      10s instead of queueing for the full 15s checkout timeout behind, say, a
      migration's ACCESS EXCLUSIVE.

  No `statement_timeout`: vault cleanup, exports and backfills legitimately
  run long statements, and DBConnection's per-query timeout already bounds the
  app side.

  The maintenance pool runs cross-tenant sweeps, so it gets a longer idle
  bound and no lock timeout. Migrations must not inherit either (a
  `CREATE INDEX CONCURRENTLY` waits on other transactions through the lock
  manager): `Engram.Release` gives the migrator `repo_parameters(:base)`.

    * `timezone: "UTC"` (`repo_parameters(:base)`, in every clause; also the
      dev/test Repo config in runtime.exs, so `mix ecto.migrate`, CI and the
      suite get it): `timestamp` columns hold UTC wall time, and any SQL that
      converts between `timestamp` and `timestamptz` goes through the session
      TimeZone. Prod RDS defaults to UTC, but a self-hosted Postgres can be
      set to anything (staging's is America/Los_Angeles).

      LOAD-BEARING, never remove it, not even after the `timestamp` ->
      `timestamptz` conversion. Ecto queries are named prepared statements
      cached per pooled connection, and Postgres fixes a parameter's type
      when the statement is prepared: a statement prepared against a
      `timestamp` column keeps a `timestamp` parameter after the column is
      ALTERed, and that parameter is converted to `timestamptz` in the
      session zone. `Engram.Repo.Utc` makes raw SQL zone-proof; it cannot fix
      that, so the pin is what keeps those statements correct.

  No `@spec`: each clause returns a compile-time constant, so any keyword
  spec is a dialyzer `contract_supertype` (see `Engram.Repo.tenant_tables/0`).
  """
  def repo_parameters(:app),
    do:
      repo_parameters(:base) ++ [idle_in_transaction_session_timeout: "60s", lock_timeout: "10s"]

  def repo_parameters(:maintenance),
    do: repo_parameters(:base) ++ [idle_in_transaction_session_timeout: "10min"]

  # The UTC pin alone: the migrator, and the dev/test Repo (config/runtime.exs).
  def repo_parameters(:base), do: [timezone: "UTC"]

  @doc """
  The dev/test `Engram.Repo` options: the env-derived connection plus the UTC
  session pin, so `mix ecto.migrate`, CI and the suite never run in a
  server's own zone. Here (not inline in runtime.exs) so a test can check it
  without evaluating runtime.exs.
  """
  @spec dev_test_repo_opts(keyword()) :: keyword()
  def dev_test_repo_opts(conn), do: conn ++ [parameters: repo_parameters(:base)]

  @doc """
  The `statement_timeout` and `lock_timeout` (ms) a request's tenant
  transactions apply, by route class (`:auth_read`, `:write`, `:account_delete`).
  The values and the measurements behind them live in `config/config.exs`
  (`:request_db_bounds`), the one place they are set.
  """
  @spec request_db_bounds(:auth_read | :write | :account_delete) :: %{
          statement: pos_integer(),
          lock: pos_integer(),
          class: :auth_read | :write | :account_delete
        }
  def request_db_bounds(:account_delete) do
    b = Application.fetch_env!(:engram, :request_db_bounds)

    %{
      statement: Keyword.fetch!(b, :account_delete),
      lock: Keyword.fetch!(b, :account_delete_lock),
      class: :account_delete
    }
  end

  def request_db_bounds(class) when class in [:auth_read, :write] do
    b = Application.fetch_env!(:engram, :request_db_bounds)
    %{statement: Keyword.fetch!(b, class), lock: Keyword.fetch!(b, :lock), class: class}
  end

  @doc """
  Per-call client timeout (ms) of the maintenance pool, set once on its repo
  config. DBConnection's 15 s default applies to every call unless the repo
  config says otherwise, and the cross-tenant sweeps legitimately run longer
  on prod data (the note_index_state pass failed with `query_canceled` /
  "queued and checked out the connection for longer than 15000ms" there).
  The database's own statement limit on `engram_maintenance` stays the hard
  bound (docs/context/maintenance-db-role.md).
  """
  @spec maintenance_timeout() :: 120_000
  def maintenance_timeout, do: 120_000

  @doc """
  Repo options of `Engram.Repo.Maintenance` except SSL, which the caller
  appends. Here (not inline in runtime.exs) so the timeout wiring is testable.
  """
  @spec maintenance_repo_opts(String.t(), pos_integer(), list()) :: keyword()
  def maintenance_repo_opts(url, pool_size, socket_options) do
    [
      url: url,
      pool_size: pool_size,
      socket_options: socket_options,
      # Keeps Ecto params out of :debug logs if anyone raises the log level.
      log: false,
      timeout: maintenance_timeout(),
      parameters: repo_parameters(:maintenance)
    ]
  end

  @default_max_lifetime_minutes 360
  # One week. Far above any sane bound, and well under the ~286,000 minutes
  # where DBConnection's jitter hash (`:erlang.phash2/2`, range < 2^32) raises
  # badarg, which it rescues into "never recycle": a silent no-op.
  @max_lifetime_cap_minutes 10_080

  @doc """
  How long a pooled Postgres connection may live before DBConnection closes
  and reopens it, the way HikariCP's `maxLifetime` and PgBouncer's
  `server_lifetime` work.

  Why: each Postgres backend keeps private caches (relcache, catcache, and
  Postgrex's named prepared statements) that only grow while it lives. On
  prod (db.t4g.small, about 1 GB left for Postgres) that grew ~9 MB per
  backend per day and pushed RDS into active swap; a deploy, which recycles
  every connection, dropped swap from 1,262 MB to 386 MB. This does the same
  on a schedule.

  `DATABASE_MAX_LIFETIME_MINUTES` (default #{@default_max_lifetime_minutes},
  `0` disables, above #{@max_lifetime_cap_minutes} fails boot). Returns `[max_lifetime: min..max]`, where `max` is `min`
  plus 25%: DBConnection hashes each connection to a point in that window,
  so a pool drains gradually instead of reconnecting all at once.

  Safe for in-flight work: DBConnection only checks the age when a
  connection is checked back in or pinged while idle, so a running query or
  transaction is never cut. Requires a reconnect backoff, which is
  DBConnection's default (we never set `backoff_type: :stop`).
  """
  @spec repo_max_lifetime((String.t() -> String.t() | nil)) :: keyword()
  def repo_max_lifetime(getenv) when is_function(getenv, 1) do
    minutes =
      case getenv.("DATABASE_MAX_LIFETIME_MINUTES") do
        v when v in [nil, ""] -> @default_max_lifetime_minutes
        v -> parse_non_neg_int!(v, "DATABASE_MAX_LIFETIME_MINUTES")
      end

    if minutes > @max_lifetime_cap_minutes do
      raise ArgumentError,
            "DATABASE_MAX_LIFETIME_MINUTES must be at most #{@max_lifetime_cap_minutes} " <>
              "(one week), got: #{minutes}; use 0 to disable"
    end

    case minutes * 60_000 do
      0 -> []
      ms -> [max_lifetime: ms..(ms + div(ms, 4))]
    end
  end

  defp parse_non_neg_int!(value, var) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> raise ArgumentError, "#{var} must be a non-negative integer, got: #{inspect(value)}"
    end
  end

  @doc """
  Builds the `Engram.Repo` SSL options from env.

    * `DATABASE_SSL` not in `~w(true 1)` → `[]` (no TLS; self-host/local pg).
    * SSL on, `DATABASE_SSL_MODE` unset/other → `[ssl: [verify: :verify_none]]`
      — the long-standing behavior, kept as the default so merging this can't
      break a running deploy.
    * SSL on, `DATABASE_SSL_MODE` in `verify-full`/`verify-peer` →
      `verify: :verify_peer` with SNI and HTTPS-style hostname verification,
      trusting `DATABASE_SSL_CA_FILE` (a PEM bundle) when set, else the OS
      trust store (`:public_key.cacerts_get/0`). This closes the MITM gap
      from `verify_none`, but is **opt-in**, since a CA/SNI mismatch would
      block DB connections.

  AWS RDS: server certs chain to private per-region RDS roots
  (`rds-ca-rsa2048-g1` etc.) that NO public trust store carries, so the OS
  store alone fails with `unknown_ca`. The image ships AWS's global bundle at
  `/app/certs/rds-global-bundle.pem`; RDS needs
  `DATABASE_SSL_MODE=verify-full` plus
  `DATABASE_SSL_CA_FILE=/app/certs/rds-global-bundle.pem`. A self-hoster on a
  publicly trusted Postgres needs only the mode. A CA file that does not exist
  raises at boot rather than failing every connection later.

  `db_host` is the Postgres host (from `DATABASE_URL`), used for SNI +
  hostname-check.
  """
  @spec database_ssl((String.t() -> String.t() | nil), String.t() | nil) :: keyword()
  def database_ssl(getenv, db_host) when is_function(getenv, 1) do
    if getenv.("DATABASE_SSL") in ["true", "1"] do
      [ssl: ssl_opts(getenv.("DATABASE_SSL_MODE"), db_host, getenv.("DATABASE_SSL_CA_FILE"))]
    else
      []
    end
  end

  defp ssl_opts(mode, db_host, ca_file) when mode in ["verify-full", "verify-peer"] do
    [
      verify: :verify_peer,
      server_name_indication: to_charlist(db_host || ""),
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ],
      depth: 4
    ] ++ trust_store(ca_file)
  end

  defp ssl_opts(_mode, _db_host, _ca_file), do: [verify: :verify_none]

  defp trust_store(ca_file) when ca_file in [nil, ""], do: [cacerts: :public_key.cacerts_get()]

  defp trust_store(ca_file) do
    if File.regular?(ca_file),
      do: [cacertfile: ca_file],
      else: raise(ArgumentError, "DATABASE_SSL_CA_FILE not found: #{ca_file}")
  end
end
