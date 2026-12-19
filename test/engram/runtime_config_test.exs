defmodule Engram.RuntimeConfigTest do
  use ExUnit.Case, async: true

  alias Engram.RuntimeConfig

  defp getenv(map), do: fn key -> Map.get(map, key) end

  describe "csv_list/1" do
    test "nil, blank and all-empty values are []" do
      for raw <- [nil, "", " ", ",", " , ,, "], do: assert(RuntimeConfig.csv_list(raw) == [])
    end

    test "trims each entry, drops empties, keeps order and inner spaces" do
      assert RuntimeConfig.csv_list(" a ,,b c, \n a\n") == ["a", "b c", "a"]
    end
  end

  describe "keyword_store/1 (search storage roadmap P2 task 8)" do
    @cur String.duplicate("c", 32)
    @next String.duplicate("n", 40)
    @kw %{"KWSEARCH_URL" => "https://kw:7700", "KWSEARCH_TOKEN_KEYS" => " #{@cur} , #{@next} "}

    test "unset: the sparse store only (self-host, default SaaS)" do
      assert RuntimeConfig.keyword_store(getenv(%{})) == []
    end

    test "KEYWORD_FEED=on: dual-write, reads stay on the sparse store" do
      cfg = RuntimeConfig.keyword_store(getenv(Map.put(@kw, "KEYWORD_FEED", "on")))
      assert cfg[:keyword_feed] == true and cfg[:keyword_read] == :sparse
      assert cfg[:kwsearch][:token_keys] == [@cur, @next], "keys are trimmed"
      assert cfg[:kwsearch][:feed_max_age_h] == 48, "the F2 horizon (Todd 2026-11-26)"
      assert cfg[:keyword_shadow_permille] == 0, "the shadow compare is off by default"
    end

    test "KWSEARCH_BREAKER_*: passed through when set, else the breaker's defaults" do
      on = Map.put(@kw, "KEYWORD_FEED", "on")
      unset = RuntimeConfig.keyword_store(getenv(on))[:kwsearch]
      refute Keyword.has_key?(unset, :breaker_failures)
      refute Keyword.has_key?(unset, :breaker_open_ms)

      set =
        on
        |> Map.merge(%{"KWSEARCH_BREAKER_FAILURES" => "8", "KWSEARCH_BREAKER_OPEN_MS" => "10000"})
        |> getenv()
        |> RuntimeConfig.keyword_store()

      assert set[:kwsearch][:breaker_failures] == 8
      assert set[:kwsearch][:breaker_open_ms] == 10_000
    end

    test "KEYWORD_SHADOW_RATE: a share from 0 to 1, anything else refuses to boot" do
      on = Map.put(@kw, "KEYWORD_FEED", "on")
      cfg = RuntimeConfig.keyword_store(getenv(Map.put(on, "KEYWORD_SHADOW_RATE", "0.05")))
      assert cfg[:keyword_shadow_permille] == 50

      for bad <- ~w(1.5 -0.1 lots) do
        assert_raise RuntimeError, ~r/KEYWORD_SHADOW_RATE/, fn ->
          RuntimeConfig.keyword_store(getenv(Map.put(on, "KEYWORD_SHADOW_RATE", bad)))
        end
      end
    end

    test "KEYWORD_READ=tantivy with the feed on boots and reads kwsearch" do
      # The read switch is a setting now (env, or the `keyword_read` flag):
      # sparse writes never stop, so rolling back is setting it to sparse.
      on = Map.put(@kw, "KEYWORD_FEED", "on")

      assert RuntimeConfig.keyword_store(getenv(Map.put(on, "KEYWORD_READ", "tantivy")))[
               :keyword_read
             ] == :tantivy

      assert RuntimeConfig.keyword_store(getenv(Map.put(on, "KEYWORD_READ", "sparse")))[
               :keyword_read
             ] == :sparse

      assert_raise RuntimeError, ~r/KEYWORD_READ must be/, fn ->
        RuntimeConfig.keyword_store(getenv(Map.put(on, "KEYWORD_READ", "Tantivy")))
      end
    end

    test "refuses anything that would stop sparse writes or read an unwritten index" do
      assert_raise RuntimeError, ~r/KEYWORD_STORE is gone/, fn ->
        RuntimeConfig.keyword_store(getenv(%{"KEYWORD_STORE" => "tantivy"}))
      end

      assert_raise RuntimeError, ~r/needs KEYWORD_FEED=on/, fn ->
        RuntimeConfig.keyword_store(getenv(%{"KEYWORD_READ" => "tantivy"}))
      end

      assert_raise RuntimeError, ~r/KEYWORD_FEED must be/, fn ->
        RuntimeConfig.keyword_store(getenv(%{"KEYWORD_FEED" => "yes"}))
      end

      assert_raise RuntimeError, ~r/KWSEARCH_TOKEN_KEYS/, fn ->
        RuntimeConfig.keyword_store(getenv(%{"KEYWORD_FEED" => "on"}))
      end
    end

    # Review N5: the same key rules as kwsearch (`Keys::parse`).
    test "token keys: under 32 bytes or more than two refuse to boot" do
      on = Map.put(@kw, "KEYWORD_FEED", "on")

      assert_raise RuntimeError, ~r/32\+ bytes/, fn ->
        RuntimeConfig.keyword_store(getenv(Map.put(on, "KWSEARCH_TOKEN_KEYS", "#{@cur},short")))
      end

      three = Enum.join([@cur, @next, @cur], ",")

      assert_raise RuntimeError, ~r/at most two/, fn ->
        RuntimeConfig.keyword_store(getenv(Map.put(on, "KWSEARCH_TOKEN_KEYS", three)))
      end
    end
  end

  describe "keyword_store/1 kwsearch TLS CA" do
    @kw_on %{
      "KEYWORD_FEED" => "on",
      "KWSEARCH_URL" => "https://kw:7700",
      "KWSEARCH_TOKEN_KEYS" => String.duplicate("c", 32)
    }

    defp ca_pem do
      %{cert: der} = :public_key.pkix_test_root_cert(~c"kwsearch test CA", digest: :sha256)
      {der, :public_key.pem_encode([{:Certificate, der, :not_encrypted}])}
    end

    defp kw(env), do: RuntimeConfig.keyword_store(getenv(Map.merge(@kw_on, env)))[:kwsearch]

    test "KWSEARCH_CA_PEM: inline PEM becomes DER cacerts" do
      {der, pem} = ca_pem()
      cfg = kw(%{"KWSEARCH_CA_PEM" => pem})
      assert cfg[:cacerts] == [der]
      assert cfg[:ca_file] == nil
    end

    test "KWSEARCH_CA_PEM takes precedence over KWSEARCH_CA_FILE" do
      {der, pem} = ca_pem()
      cfg = kw(%{"KWSEARCH_CA_PEM" => pem, "KWSEARCH_CA_FILE" => "/etc/kw/ca.pem"})
      assert cfg[:cacerts] == [der]
      assert cfg[:ca_file] == nil, "the file is ignored when the inline PEM is set"
    end

    test "KWSEARCH_CA_FILE alone still works, blank inline PEM is unset" do
      cfg = kw(%{"KWSEARCH_CA_FILE" => "/etc/kw/ca.pem", "KWSEARCH_CA_PEM" => "  "})
      assert cfg[:ca_file] == "/etc/kw/ca.pem"
      assert cfg[:cacerts] == nil
    end

    test "KWSEARCH_CA_PEM with no certificate refuses to boot" do
      assert_raise RuntimeError, ~r/KWSEARCH_CA_PEM holds no certificate/, fn ->
        kw(%{"KWSEARCH_CA_PEM" => "not a pem"})
      end
    end
  end

  describe "service_flags/1" do
    @appconfig %{
      "SERVICE_FLAGS_APPCONFIG_APPLICATION" => "a1",
      "SERVICE_FLAGS_APPCONFIG_ENVIRONMENT" => "e1",
      "SERVICE_FLAGS_APPCONFIG_PROFILE" => "p1",
      "AWS_REGION" => "us-east-1"
    }

    test "prod: the AppConfig ids and region" do
      assert RuntimeConfig.service_flags(getenv(@appconfig)) ==
               {:appconfig,
                %{application: "a1", environment: "e1", profile: "p1", region: "us-east-1"}}
    end

    test "prod with a missing id or region refuses to boot" do
      for var <- Map.keys(@appconfig) -- ["SERVICE_FLAGS_APPCONFIG_APPLICATION"] do
        assert_raise RuntimeError, ~r/#{var}/, fn ->
          RuntimeConfig.service_flags(getenv(Map.put(@appconfig, var, " ")))
        end
      end
    end

    test "staging: the file" do
      assert RuntimeConfig.service_flags(getenv(%{"SERVICE_FLAGS_FILE" => "/etc/f.json"})) ==
               {:file, "/etc/f.json"}
    end

    test "self-host: no source (blank counts as unset)" do
      assert RuntimeConfig.service_flags(getenv(%{})) == nil
      assert RuntimeConfig.service_flags(getenv(%{"SERVICE_FLAGS_FILE" => ""})) == nil
    end
  end

  describe "billing_enabled/2" do
    # SaaS prod sets ENGRAM_SAAS_ONLY=true (engram-infra prod ecs.tf). A missing
    # or blank PADDLE_API_KEY there used to derive billing_enabled=false and
    # silently drop billing, per-plan embed models and the onboarding gate.
    @saas %{"ENGRAM_SAAS_ONLY" => "true"}

    test "SaaS prod with a Paddle key has billing on" do
      assert RuntimeConfig.billing_enabled(
               getenv(Map.put(@saas, "PADDLE_API_KEY", "pdl_x")),
               :clerk
             )
    end

    test "SaaS prod without PADDLE_API_KEY refuses to boot" do
      assert_raise RuntimeError, ~r/PADDLE_API_KEY/, fn ->
        RuntimeConfig.billing_enabled(getenv(@saas), :clerk)
      end
    end

    test "SaaS prod with a blank or whitespace PADDLE_API_KEY refuses to boot" do
      for blank <- ["", "  ", "\n"] do
        assert_raise RuntimeError, ~r/PADDLE_API_KEY/, fn ->
          RuntimeConfig.billing_enabled(getenv(Map.put(@saas, "PADDLE_API_KEY", blank)), :clerk)
        end
      end
    end

    # Self-host runs billing off by design.
    test "self-host without a key stays billing-off and boots" do
      refute RuntimeConfig.billing_enabled(getenv(%{}), :local)
      refute RuntimeConfig.billing_enabled(getenv(%{"ENGRAM_SAAS_ONLY" => "false"}), :local)
    end

    # Staging/FastRaid: clerk auth but no ENGRAM_SAAS_ONLY, so no new boot failure.
    test "clerk without ENGRAM_SAAS_ONLY keeps the old derivation" do
      refute RuntimeConfig.billing_enabled(getenv(%{}), :clerk)
      assert RuntimeConfig.billing_enabled(getenv(%{"PADDLE_API_KEY" => "pdl_x"}), :clerk)
    end
  end

  describe "http_compression/1" do
    # Cloudflare compresses at the edge, so origin compression in SaaS is pure
    # CPU (9% of web CPU in the 2026-10-17 profile, all :zlib.gzip/1).
    test "SaaS behind the edge sends responses uncompressed" do
      assert RuntimeConfig.http_compression(getenv(%{"ENGRAM_SAAS_ONLY" => "true"})) ==
               [compress: false]
    end

    # No edge in front of a self-host, so it keeps compressing, but with
    # deflate at level 1: Bandit's gzip has no level knob (:zlib.gzip/1).
    test "self-host prefers deflate at level 1, gzip as the fallback" do
      for env <- [%{}, %{"ENGRAM_SAAS_ONLY" => "false"}] do
        assert RuntimeConfig.http_compression(getenv(env)) == [
                 compress: true,
                 response_encodings: ~w(deflate gzip x-gzip),
                 deflate_options: [level: 1]
               ]
      end
    end
  end

  describe "envelope_compression/1" do
    test "unset leaves the config.exs default alone" do
      assert RuntimeConfig.envelope_compression(getenv(%{})) == :unset
    end

    test "false and 0 turn it off, true and 1 on" do
      for {v, want} <- [{"false", false}, {"0", false}, {"true", true}, {"1", true}] do
        assert RuntimeConfig.envelope_compression(getenv(%{"ENVELOPE_COMPRESSION" => v})) ==
                 {:ok, want}
      end
    end

    test "anything else fails loud" do
      assert_raise RuntimeError, ~r/ENVELOPE_COMPRESSION/, fn ->
        RuntimeConfig.envelope_compression(getenv(%{"ENVELOPE_COMPRESSION" => "off"}))
      end
    end
  end

  describe "rate_limit_overrides/0" do
    # Pins the exact env var names + application env keys. A typo in either half
    # is a silent regression: the CI stack stops being able to loosen a limiter,
    # or (worse) a limiter reads a key nothing ever sets.
    test "lists every CI-overridable limiter" do
      assert RuntimeConfig.rate_limit_overrides() == [
               {"RATE_LIMIT_AUTH_OVERRIDE", :rate_limit_auth_override},
               {"PRE_AUTH_RATE_LIMIT_OVERRIDE", :pre_auth_rate_limit_override},
               {"CRDT_MSG_RATE_LIMIT_OVERRIDE", :crdt_msg_rate_limit_override},
               {"CRDT_HS_RATE_LIMIT_OVERRIDE", :crdt_hs_rate_limit_override},
               {"VAULT_CREATE_RATE_LIMIT_OVERRIDE", :vault_create_rate_limit_override},
               {"CLIENT_LOG_LINE_BUDGET_OVERRIDE", :client_log_line_budget_override}
             ]
    end
  end

  describe "drain_overrides/0" do
    # Pins the env var names and the NESTED config targets. These turn the #1152
    # room drain ON in a CI stack — the only place it ever runs against a real
    # client — so a typo silently reverts the e2e suite to never exercising it.
    test "lists the CRDT room-drain levers with their module + key targets" do
      assert RuntimeConfig.drain_overrides() == [
               {"CRDT_IDLE_EXIT_MS", {Engram.Notes.CrdtCheckpointTimer, :idle_exit_ms}},
               {"CRDT_MAX_RESIDENT_ROOMS", {Engram.Notes.CrdtRoomLru, :max_resident}},
               {"CRDT_LRU_SWEEP_MS", {Engram.Notes.CrdtRoomLru, :sweep_interval_ms}}
             ]
    end

    # The sweep interval is not optional trivia: it defaults to 30s and most e2e
    # tests finish inside that, so capping residency WITHOUT lowering the sweep
    # arms the LRU and never fires it — coverage that looks real and is not.
    test "the sweep interval is overridable, not just the cap" do
      assert {"CRDT_LRU_SWEEP_MS", {Engram.Notes.CrdtRoomLru, :sweep_interval_ms}} in RuntimeConfig.drain_overrides()
    end

    # The gate matters more here than for a rate limiter: a stray
    # CRDT_IDLE_EXIT_MS reaching production would start draining rooms on a
    # timer in a deployment that has never exercised that path.
    for {var, _target} <- RuntimeConfig.drain_overrides() do
      test "#{var} is ignored outside CI" do
        assert RuntimeConfig.ci_gated_int_override(
                 getenv(%{unquote(var) => "5000"}),
                 unquote(var)
               ) ==
                 {:ignored, "5000"}
      end

      test "#{var} applies when CI=true" do
        env = getenv(%{unquote(var) => "5000", "CI" => "true"})
        assert RuntimeConfig.ci_gated_int_override(env, unquote(var)) == {:ok, 5000}
      end
    end
  end

  describe "client_logs_persist_all?/2" do
    test "SaaS (billing on, not CI) filters" do
      refute RuntimeConfig.client_logs_persist_all?(getenv(%{}), true)
    end

    test "self-host (billing off) keeps every line: client_logs is its only log store" do
      assert RuntimeConfig.client_logs_persist_all?(getenv(%{}), false)
    end

    test "CI keeps every line for the e2e log oracle, even with billing on" do
      assert RuntimeConfig.client_logs_persist_all?(getenv(%{"CI" => "true"}), true)
    end
  end

  describe "ci_gated_int_override/2" do
    # Run the full gating contract against every override so no limiter can
    # drift onto a different rule.
    for {var, _key} <- RuntimeConfig.rate_limit_overrides() do
      test "#{var} applies only when CI=true" do
        env = getenv(%{unquote(var) => "100000", "CI" => "true"})
        assert RuntimeConfig.ci_gated_int_override(env, unquote(var)) == {:ok, 100_000}
      end

      test "#{var} is ignored when CI is unset (e.g. a stray prod env var)" do
        env = getenv(%{unquote(var) => "100000"})
        assert RuntimeConfig.ci_gated_int_override(env, unquote(var)) == {:ignored, "100000"}
      end

      test "#{var} is ignored when CI is set to something other than true" do
        env = getenv(%{unquote(var) => "100000", "CI" => "false"})
        assert RuntimeConfig.ci_gated_int_override(env, unquote(var)) == {:ignored, "100000"}
      end

      test "#{var} returns :none when absent" do
        assert RuntimeConfig.ci_gated_int_override(getenv(%{"CI" => "true"}), unquote(var)) ==
                 :none
      end

      test "#{var} returns :none when blank" do
        env = getenv(%{unquote(var) => "", "CI" => "true"})
        assert RuntimeConfig.ci_gated_int_override(env, unquote(var)) == :none
      end
    end

    test "each override reads only its own env var" do
      env = getenv(%{"RATE_LIMIT_AUTH_OVERRIDE" => "1000", "CI" => "true"})

      assert RuntimeConfig.ci_gated_int_override(env, "RATE_LIMIT_AUTH_OVERRIDE") == {:ok, 1000}
      assert RuntimeConfig.ci_gated_int_override(env, "PRE_AUTH_RATE_LIMIT_OVERRIDE") == :none
      assert RuntimeConfig.ci_gated_int_override(env, "CRDT_MSG_RATE_LIMIT_OVERRIDE") == :none
      assert RuntimeConfig.ci_gated_int_override(env, "CRDT_HS_RATE_LIMIT_OVERRIDE") == :none
    end
  end

  describe "auth_provider/2" do
    test "an explicit provider is honoured" do
      assert RuntimeConfig.auth_provider(getenv(%{"AUTH_PROVIDER" => "clerk"}), :prod) == :clerk
      assert RuntimeConfig.auth_provider(getenv(%{"AUTH_PROVIDER" => "local"}), :prod) == :local
    end

    test "an unknown provider refuses to boot" do
      assert_raise RuntimeError, ~r/AUTH_PROVIDER/, fn ->
        RuntimeConfig.auth_provider(getenv(%{"AUTH_PROVIDER" => "none"}), :prod)
      end
    end

    # A SaaS task definition that lost AUTH_PROVIDER would boot with password
    # registration and the admin plane open over customer data.
    test "unset in prod with any SaaS variable refuses to boot" do
      for {var, value} <- [
            {"ENGRAM_SAAS_ONLY", "true"},
            {"CLERK_JWKS_URL", "https://x.clerk.accounts.dev/.well-known/jwks.json"},
            {"CLERK_ISSUER", "https://x.clerk.accounts.dev"},
            {"CLERK_PUBLISHABLE_KEY", "pk_live_x"},
            {"CLERK_SECRET_KEY", "sk_live_x"},
            {"PADDLE_API_KEY", "pdl_x"}
          ] do
        assert_raise RuntimeError, ~r/AUTH_PROVIDER/, fn ->
          RuntimeConfig.auth_provider(getenv(%{var => value}), :prod)
        end
      end
    end

    test "SaaS-only with local auth refuses to boot" do
      assert_raise RuntimeError, ~r/AUTH_PROVIDER/, fn ->
        RuntimeConfig.auth_provider(
          getenv(%{"AUTH_PROVIDER" => "local", "ENGRAM_SAAS_ONLY" => "true"}),
          :prod
        )
      end
    end

    # Self-host images ship without AUTH_PROVIDER; they must keep booting.
    test "unset in prod with no SaaS variable is self-host: local" do
      assert RuntimeConfig.auth_provider(getenv(%{}), :prod) == :local
      assert RuntimeConfig.auth_provider(getenv(%{"CLERK_JWKS_URL" => ""}), :prod) == :local

      assert RuntimeConfig.auth_provider(getenv(%{"ENGRAM_SAAS_ONLY" => "false"}), :prod) ==
               :local
    end

    test "dev and test default to local whatever else is set" do
      assert RuntimeConfig.auth_provider(getenv(%{"PADDLE_API_KEY" => "pdl_x"}), :dev) == :local
      assert RuntimeConfig.auth_provider(getenv(%{"CLERK_ISSUER" => "x"}), :test) == :local
    end
  end

  describe "clerk_authorized_parties/1" do
    test "parses a comma-separated list" do
      env = getenv(%{"CLERK_AUTHORIZED_PARTIES" => " https://a.test, ,https://b.test "})
      assert RuntimeConfig.clerk_authorized_parties(env) == ["https://a.test", "https://b.test"]
    end

    # An empty allowlist accepts tokens minted for any origin of the Clerk
    # instance. SaaS prod must never run that way.
    test "SaaS-only with an empty or missing allowlist refuses to boot" do
      for value <- [nil, "", " , "] do
        env = getenv(%{"ENGRAM_SAAS_ONLY" => "true", "CLERK_AUTHORIZED_PARTIES" => value})

        assert_raise RuntimeError, ~r/CLERK_AUTHORIZED_PARTIES/, fn ->
          RuntimeConfig.clerk_authorized_parties(env)
        end
      end
    end

    test "outside SaaS-only an empty allowlist is still allowed (self-host, staging)" do
      assert RuntimeConfig.clerk_authorized_parties(getenv(%{})) == []
    end
  end

  describe "validate_saas_origins!/3" do
    test "raises when a Clerk (saas) deploy has no PHX_HOST and is not CI" do
      assert_raise RuntimeError, ~r/PHX_HOST/, fn ->
        RuntimeConfig.validate_saas_origins!(:clerk, nil, false)
      end
    end

    test "does NOT raise in CI (the e2e-clerk stack runs Clerk auth on localhost without PHX_HOST)" do
      assert RuntimeConfig.validate_saas_origins!(:clerk, nil, true) == :ok
    end

    test "passes for a Clerk deploy with PHX_HOST set" do
      assert RuntimeConfig.validate_saas_origins!(
               :clerk,
               %{origins: ["https://app.engram.page"]},
               false
             ) == :ok
    end

    test "passes for self-host (local auth) without PHX_HOST — same-origin is fine" do
      assert RuntimeConfig.validate_saas_origins!(:local, nil, false) == :ok
    end
  end

  describe "jwt_secret!/1" do
    test "a 32-byte secret is accepted" do
      secret = String.duplicate("s", 32)
      assert RuntimeConfig.jwt_secret!(secret) == secret
    end

    test "a missing, empty or short secret refuses to boot" do
      for secret <- [nil, "", String.duplicate("s", 31)] do
        assert_raise RuntimeError, ~r/JWT_SECRET/, fn -> RuntimeConfig.jwt_secret!(secret) end
      end
    end
  end

  describe "secret_key_base_previous!/1" do
    test "unset or empty is nil: only the current key verifies" do
      assert RuntimeConfig.secret_key_base_previous!(nil) == nil
      assert RuntimeConfig.secret_key_base_previous!("") == nil
    end

    # The prod runbook mints SECRET_KEY_BASE as `openssl rand -base64 48 |
    # tr -d "=+/" | cut -c1-64`, usually ~62 bytes. The old key must load
    # back as the previous one, or the rotation crashes boot.
    test "a key from the prod runbook (under 64 bytes) is accepted" do
      old = String.duplicate("k", 61)
      assert RuntimeConfig.secret_key_base_previous!(old) == old
    end

    test "a short key refuses to boot" do
      assert_raise RuntimeError, ~r/SECRET_KEY_BASE_PREVIOUS/, fn ->
        RuntimeConfig.secret_key_base_previous!(String.duplicate("k", 31))
      end
    end
  end

  describe "database_ssl/2" do
    test "returns [] when DATABASE_SSL is off (self-host / local pg)" do
      assert RuntimeConfig.database_ssl(getenv(%{}), "db.local") == []
      assert RuntimeConfig.database_ssl(getenv(%{"DATABASE_SSL" => "false"}), "db.local") == []
    end

    test "defaults to verify_none when SSL is on but no mode set (unchanged prod behavior)" do
      env = getenv(%{"DATABASE_SSL" => "true"})
      assert [ssl: opts] = RuntimeConfig.database_ssl(env, "db.rds.amazonaws.com")
      assert opts[:verify] == :verify_none
      refute Keyword.has_key?(opts, :cacerts)
    end

    test "verify-full enables peer verification with the OS trust store + SNI + hostname check" do
      env = getenv(%{"DATABASE_SSL" => "true", "DATABASE_SSL_MODE" => "verify-full"})
      assert [ssl: opts] = RuntimeConfig.database_ssl(env, "db.rds.amazonaws.com")
      assert opts[:verify] == :verify_peer
      assert opts[:server_name_indication] == ~c"db.rds.amazonaws.com"
      assert Keyword.has_key?(opts, :cacerts)
      assert Keyword.has_key?(opts, :customize_hostname_check)
    end

    test "verify-full is ignored when SSL itself is off (must opt into TLS first)" do
      env = getenv(%{"DATABASE_SSL_MODE" => "verify-full"})
      assert RuntimeConfig.database_ssl(env, "db.rds.amazonaws.com") == []
    end

    @tag :tmp_dir
    test "verify-full with DATABASE_SSL_CA_FILE trusts that bundle instead of the OS store",
         %{tmp_dir: dir} do
      path = Path.join(dir, "ca.pem")
      File.write!(path, "")

      env =
        getenv(%{
          "DATABASE_SSL" => "true",
          "DATABASE_SSL_MODE" => "verify-full",
          "DATABASE_SSL_CA_FILE" => path
        })

      assert [ssl: opts] = RuntimeConfig.database_ssl(env, "db.rds.amazonaws.com")
      assert opts[:cacertfile] == path
      refute Keyword.has_key?(opts, :cacerts)
    end

    test "a DATABASE_SSL_CA_FILE that does not exist refuses to boot" do
      env =
        getenv(%{
          "DATABASE_SSL" => "true",
          "DATABASE_SSL_MODE" => "verify-full",
          "DATABASE_SSL_CA_FILE" => "/nonexistent/rds.pem"
        })

      assert_raise ArgumentError, ~r/DATABASE_SSL_CA_FILE/, fn ->
        RuntimeConfig.database_ssl(env, "db.rds.amazonaws.com")
      end
    end

    # A real handshake: a server whose cert chains to a PRIVATE root (as an
    # RDS cert does) is accepted only when that root is in DATABASE_SSL_CA_FILE
    # and the hostname matches.
    @tag :tmp_dir
    test "verify-full handshakes against a private CA only via the CA file, with hostname check",
         %{tmp_dir: dir} do
      %{server_config: server, client_config: client} =
        :public_key.pkix_test_data(%{
          server_chain: %{
            root: [key: {:rsa, 2048, 65_537}, digest: :sha256],
            peer: [
              key: {:rsa, 2048, 65_537},
              digest: :sha256,
              extensions: [
                {:Extension, {2, 5, 29, 17}, false, [{:dNSName, ~c"localhost"}]}
              ]
            ]
          },
          client_chain: %{
            root: [key: {:rsa, 2048, 65_537}, digest: :sha256],
            peer: [key: {:rsa, 2048, 65_537}, digest: :sha256]
          }
        })

      ca_file = Path.join(dir, "private-root.pem")

      File.write!(
        ca_file,
        :public_key.pem_encode(
          for der <- client[:cacerts], do: {:Certificate, der, :not_encrypted}
        )
      )

      {:ok, listen} =
        :ssl.listen(0,
          cert: server[:cert],
          key: server[:key],
          cacerts: server[:cacerts],
          reuseaddr: true
        )

      {:ok, {_, port}} = :ssl.sockname(listen)

      accept = fn ->
        Task.async(fn ->
          with {:ok, sock} <- :ssl.transport_accept(listen, 5_000) do
            :ssl.handshake(sock, 5_000)
          end
        end)
      end

      connect = fn env, host ->
        [ssl: opts] = RuntimeConfig.database_ssl(getenv(env), host)
        server_task = accept.()
        result = :ssl.connect(~c"localhost", port, opts, 5_000)
        Task.await(server_task)
        with {:ok, s} <- result, do: :ssl.close(s)
        result
      end

      base = %{"DATABASE_SSL" => "true", "DATABASE_SSL_MODE" => "verify-full"}

      assert {:ok, _} = connect.(Map.put(base, "DATABASE_SSL_CA_FILE", ca_file), "localhost")

      assert {:error, {:tls_alert, {:unknown_ca, _}}} = connect.(base, "localhost")

      assert {:error, {:tls_alert, {:bad_certificate, reason}}} =
               connect.(Map.put(base, "DATABASE_SSL_CA_FILE", ca_file), "db.example.com")

      assert to_string(reason) =~ "hostname_check_failed"

      :ssl.close(listen)
    end

    test "the shipped RDS bundle holds the prod region's RDS roots" do
      certs =
        "certs/rds-global-bundle.pem"
        |> File.read!()
        |> :public_key.pem_decode()

      subjects =
        for {:Certificate, der, _} <- certs do
          der
          |> :public_key.pkix_decode_cert(:otp)
          |> elem(1)
          |> elem(6)
          |> :public_key.pkix_normalize_name()
          |> inspect()
        end

      assert Enum.any?(subjects, &(&1 =~ "Amazon RDS us-east-1 Root CA RSA2048 G1"))
    end
  end

  test "the maintenance repo options carry the long client timeout" do
    opts = RuntimeConfig.maintenance_repo_opts("ecto://u:p@h/db", 2, [:inet6])

    assert opts[:timeout] == RuntimeConfig.maintenance_timeout()
    assert opts[:timeout] > 15_000
    assert opts[:url] == "ecto://u:p@h/db"
    assert opts[:pool_size] == 2
    assert opts[:socket_options] == [:inet6]
  end

  describe "repo_max_lifetime/1" do
    @six_hours 6 * 60 * 60 * 1000

    test "defaults to recycling connections after 6h, jittered over the next 90 min" do
      assert RuntimeConfig.repo_max_lifetime(getenv(%{})) ==
               [max_lifetime: @six_hours..(@six_hours + div(@six_hours, 4))]
    end

    test "DATABASE_MAX_LIFETIME_MINUTES overrides the bound" do
      assert [max_lifetime: 3_600_000..4_500_000] =
               RuntimeConfig.repo_max_lifetime(getenv(%{"DATABASE_MAX_LIFETIME_MINUTES" => "60"}))
    end

    test "0 disables recycling (connections live as long as the node)" do
      assert RuntimeConfig.repo_max_lifetime(getenv(%{"DATABASE_MAX_LIFETIME_MINUTES" => "0"})) ==
               []
    end

    test "an empty value falls back to the default" do
      assert [max_lifetime: @six_hours.._//1] =
               RuntimeConfig.repo_max_lifetime(getenv(%{"DATABASE_MAX_LIFETIME_MINUTES" => ""}))
    end

    test "garbage or negative values fail boot loudly" do
      for bad <- ["abc", "-5", "6h"] do
        assert_raise ArgumentError, fn ->
          RuntimeConfig.repo_max_lifetime(getenv(%{"DATABASE_MAX_LIFETIME_MINUTES" => bad}))
        end
      end
    end

    test "values above one week fail boot instead of silently never recycling" do
      assert [max_lifetime: _] =
               RuntimeConfig.repo_max_lifetime(
                 getenv(%{"DATABASE_MAX_LIFETIME_MINUTES" => "10080"})
               )

      for big <- ["10081", "300000"] do
        assert_raise ArgumentError, ~r/at most 10080/, fn ->
          RuntimeConfig.repo_max_lifetime(getenv(%{"DATABASE_MAX_LIFETIME_MINUTES" => big}))
        end
      end
    end

    test "the range is one DBConnection accepts (non-negative, step 1)" do
      [max_lifetime: %Range{first: first, last: last, step: 1}] =
        RuntimeConfig.repo_max_lifetime(getenv(%{}))

      assert first >= 0 and last > first
    end
  end

  test "config/runtime.exs applies the max lifetime to the app and maintenance repos" do
    src = File.read!("config/runtime.exs")
    assert src =~ "Engram.RuntimeConfig.repo_max_lifetime(&System.get_env/1)"
    # Appended to both pools' option lists, not just computed.
    assert length(String.split(src, "++ repo_max_lifetime")) == 3
  end

  test "the migration-lock connection never recycles (it holds a session lock)" do
    src = File.read!("lib/engram/release.ex")
    assert src =~ ~r/Keyword\.drop\(\[[^\]]*:max_lifetime/
  end

  test "config/runtime.exs builds the maintenance repo from those options" do
    src = File.read!("config/runtime.exs")
    assert src =~ "Engram.RuntimeConfig.maintenance_repo_opts("
  end
end
