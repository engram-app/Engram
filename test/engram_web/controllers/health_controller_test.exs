defmodule EngramWeb.HealthControllerTest do
  use EngramWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  setup tags do
    if tags[:auth] do
      Application.put_env(:engram, :auth_provider, :local)
      on_exit(fn -> Application.put_env(:engram, :auth_provider, :local) end)
    end

    :ok
  end

  test "GET /health returns 200 with status ok", %{conn: conn} do
    conn = get(conn, "/api/health")
    body = json_response(conn, 200)
    assert body["status"] == "ok"
    assert is_binary(body["version"])
  end

  describe "GET /health build_sha" do
    # `version` comes from mix.exs, which release-please keeps STICKY between
    # cuts — so it cannot change on a non-release deploy and is useless as a
    # "did my merge ship?" probe. build_sha is baked into the image at build
    # time (Dockerfile ARG RELEASE_SHA) precisely so that question is
    # answerable over HTTP instead of `docker inspect` on the host.
    setup do
      original = System.get_env("RELEASE_SHA")

      on_exit(fn ->
        if original,
          do: System.put_env("RELEASE_SHA", original),
          else: System.delete_env("RELEASE_SHA")
      end)

      :ok
    end

    test "reports the baked build sha when set", %{conn: conn} do
      System.put_env("RELEASE_SHA", "e998801abc")

      body = conn |> get("/api/health") |> json_response(200)

      assert body["build_sha"] == "e998801abc"
    end

    test "is nil when unset, so a local or self-host build reads as unknown", %{conn: conn} do
      System.delete_env("RELEASE_SHA")

      body = conn |> get("/api/health") |> json_response(200)

      assert body["build_sha"] == nil
    end

    test "treats an empty value as unset rather than reporting an empty sha", %{conn: conn} do
      # Mirrors the Sentry `release` coercion in config/runtime.exs: a blank
      # env var is "not configured", not a real (empty) release identifier.
      System.put_env("RELEASE_SHA", "")

      body = conn |> get("/api/health") |> json_response(200)

      assert body["build_sha"] == nil
    end
  end

  describe "GET /health/deep (ALB readiness — Postgres only)" do
    test "returns 200 with postgres ok when DB is running", %{conn: conn} do
      conn = get(conn, "/api/health/deep")
      body = json_response(conn, 200)

      assert body["status"] == "ok"
      assert body["checks"] == %{"postgres" => "ok"}
    end

    # A tenant's lock convoy drains the request pool; readiness must not wait
    # behind it, or the ALB pulls a task whose database is fine.
    test "never touches the request pool", %{conn: conn} do
      test = self()
      id = {__MODULE__, :repo_query}

      :telemetry.attach(
        id,
        [:engram, :repo, :query],
        fn _, _, _, _ -> if self() == test, do: send(test, :request_pool_query) end,
        nil
      )

      try do
        assert %{"checks" => %{"postgres" => "ok"}} =
                 conn |> get("/api/health/deep") |> json_response(200)
      after
        :telemetry.detach(id)
      end

      refute_received :request_pool_query
    end

    test "the probe reconnects within 5 s of the database coming back" do
      opts = Engram.HealthProbe.connection_opts()

      assert opts[:backoff_max] == 5_000
      assert opts[:pool_size] == 1
    end

    test "a dead database still fails readiness", %{conn: conn} do
      # Nothing listens on port 1: the probe connection can never connect.
      {:ok, dead} =
        Postgrex.start_link(
          hostname: "127.0.0.1",
          port: 1,
          database: "none",
          username: "none",
          queue_target: 50,
          queue_interval: 100
        )

      Application.put_env(:engram, :health_probe_conn, dead)
      on_exit(fn -> Application.delete_env(:engram, :health_probe_conn) end)

      capture_log(fn ->
        body = conn |> get("/api/health/deep") |> json_response(503)
        send(self(), {:body, body})
      end)

      assert_received {:body, body}
      assert body["status"] == "degraded"
      assert body["checks"]["postgres"] =~ "error"
    end

    test "does NOT include qdrant or any non-essential dep", %{conn: conn} do
      # Qdrant outages must not pull tasks from the ALB. Search will 500
      # via the search route; ALB readiness stays narrow on Postgres.
      conn = get(conn, "/api/health/deep")
      body = json_response(conn, 200)

      refute Map.has_key?(body["checks"], "qdrant")
      refute Map.has_key?(body["checks"], "redis")
      refute Map.has_key?(body["checks"], "s3")
    end
  end

  describe "GET /health/deep cluster readiness gate (clustered deploys only)" do
    setup do
      # The log-once flag is node-global; reset around every test in this
      # block so grace-expired test ordering can't leak between tests.
      log_once_key = {EngramWeb.HealthController, :cluster_grace_expired_logged}
      :persistent_term.erase(log_once_key)

      on_exit(fn ->
        :persistent_term.erase(log_once_key)
        Application.delete_env(:engram, :dns_cluster_query)
        Application.delete_env(:engram, :cluster_readiness_opts)
        # The gate's 30 s tick may have read the env above; re-evaluate clean.
        Engram.Crypto.CompressionGate.refresh()
      end)
    end

    test "omits the cluster check entirely when not clustered (self-host shape unchanged)", %{
      conn: conn
    } do
      conn = get(conn, "/api/health/deep")
      refute Map.has_key?(json_response(conn, 200)["checks"], "cluster")
    end

    test "503 while other nodes are discoverable but unjoined (boot window)", %{conn: conn} do
      Application.put_env(:engram, :dns_cluster_query, "app.engram.internal")

      Application.put_env(:engram, :cluster_readiness_opts,
        peers: fn -> [] end,
        resolver: fn _ -> ["10.0.0.9"] end,
        self_ip: "10.0.0.7",
        uptime_ms: 1_000,
        grace_ms: 60_000
      )

      conn = get(conn, "/api/health/deep")
      body = json_response(conn, 503)
      assert body["status"] == "degraded"
      assert body["checks"]["cluster"] == "waiting: cluster_unjoined"
    end

    test "200 once a peer is joined", %{conn: conn} do
      Application.put_env(:engram, :dns_cluster_query, "app.engram.internal")

      Application.put_env(:engram, :cluster_readiness_opts,
        peers: fn -> [:"engram@10.0.0.9"] end,
        resolver: fn _ -> ["10.0.0.9"] end
      )

      conn = get(conn, "/api/health/deep")
      assert json_response(conn, 200)["checks"]["cluster"] == "ok"
    end

    test "200 when legitimately alone (first task / scale-to-1)", %{conn: conn} do
      Application.put_env(:engram, :dns_cluster_query, "app.engram.internal")

      Application.put_env(:engram, :cluster_readiness_opts,
        peers: fn -> [] end,
        resolver: fn _ -> [] end
      )

      conn = get(conn, "/api/health/deep")
      assert json_response(conn, 200)["checks"]["cluster"] == "ok: alone"
    end

    test "200 with warning once the boot grace expires — a discovery outage cannot wedge a deploy",
         %{conn: conn} do
      Application.put_env(:engram, :dns_cluster_query, "app.engram.internal")

      Application.put_env(:engram, :cluster_readiness_opts,
        peers: fn -> [] end,
        resolver: fn _ -> ["10.0.0.9"] end,
        self_ip: "10.0.0.7",
        uptime_ms: 120_000,
        grace_ms: 60_000
      )

      conn = get(conn, "/api/health/deep")
      assert json_response(conn, 200)["checks"]["cluster"] == "ok: unjoined_grace_expired"
    end

    test "logs the grace-expired warning only once, then debug — a sustained split must not spam the alert",
         %{conn: conn} do
      Application.put_env(:engram, :dns_cluster_query, "app.engram.internal")

      Application.put_env(:engram, :cluster_readiness_opts,
        peers: fn -> [] end,
        resolver: fn _ -> ["10.0.0.9"] end,
        self_ip: "10.0.0.7",
        uptime_ms: 120_000,
        grace_ms: 60_000
      )

      first_log = capture_log(fn -> get(conn, "/api/health/deep") end)
      assert first_log =~ "cluster readiness: unjoined past boot grace"

      # Second probe of the same sustained split must not repeat the
      # warning — test.exs pins `logger level: :warning`, so a debug-level
      # re-log is silently dropped rather than needing string matching here.
      second_log = capture_log(fn -> get(conn, "/api/health/deep") end)
      refute second_log =~ "cluster readiness: unjoined past boot grace"
    end
  end

  describe "GET /health/diagnostics (admin-only full dep matrix)" do
    @tag :auth
    test "rejects unauthenticated requests with 401", %{conn: conn} do
      conn = get(conn, "/api/health/diagnostics")
      assert json_response(conn, 401)
    end

    @tag :auth
    test "rejects non-admin members with 403", %{conn: conn} do
      member = insert(:user, role: "member")
      conn = conn |> authenticate(member) |> get("/api/health/diagnostics")
      assert json_response(conn, 403)
    end

    @tag :auth
    test "admin gets 200 with full dep matrix", %{conn: conn} do
      admin = insert(:user, role: "admin")
      conn = conn |> authenticate(admin) |> get("/api/health/diagnostics")
      body = json_response(conn, 200)

      assert is_map(body["checks"])
      # Each dep must appear with a status string ("ok" or "error: ...").
      # Reachability is asserted per-dep elsewhere; here we lock the shape.
      for dep <- ~w(postgres qdrant s3 kms voyage paddle clerk_jwks) do
        assert Map.has_key?(body["checks"], dep), "missing #{dep} in diagnostics matrix"
        assert is_binary(body["checks"][dep]), "#{dep} status must be a string"
      end

      # "verified" in prod (canary enabled, app booted → guard passed).
      # "disabled" in test (config :engram, :boot_canary_enabled, false).
      assert body["boot_canary"] in ["verified", "disabled"]
    end
  end

  # Version and build SHA map prod to an exact commit of the public repo, so
  # they are not served through the public edge. Health checks and LAN
  # callers (the staging deploy check) reach the app without Cloudflare's
  # CF-Connecting-IP header and still get them; admins get them on
  # /api/health/diagnostics.
  describe "build info exposure" do
    setup do
      original = System.get_env("RELEASE_SHA")
      System.put_env("RELEASE_SHA", "e998801abc")

      on_exit(fn ->
        if original,
          do: System.put_env("RELEASE_SHA", original),
          else: System.delete_env("RELEASE_SHA")
      end)

      :ok
    end

    test "a request through the public edge gets status only", %{conn: conn} do
      body =
        conn
        |> put_req_header("cf-connecting-ip", "203.0.113.7")
        |> get("/api/health")
        |> json_response(200)

      assert body == %{"status" => "ok"}
    end

    test "a direct request (health check, LAN) still gets version and build_sha", %{conn: conn} do
      body = conn |> get("/api/health") |> json_response(200)
      assert body["build_sha"] == "e998801abc"
      assert is_binary(body["version"])
    end

    @tag :auth
    test "an admin gets them on diagnostics", %{conn: conn} do
      admin = insert(:user, role: "admin")

      body =
        conn
        |> put_req_header("cf-connecting-ip", "203.0.113.7")
        |> authenticate(admin)
        |> get("/api/health/diagnostics")
        |> json_response(200)

      assert body["build_sha"] == "e998801abc"
      assert is_binary(body["version"])
    end
  end

  # /deep runs a Postgres round trip. The ALB and container probes reach it
  # directly and are never limited; through the public edge it is limited
  # per client address.
  describe "GET /health/deep rate limit" do
    setup do
      EngramWeb.RateLimiter.reset_buckets!()
      :ok
    end

    test "public callers are limited per address", %{conn: conn} do
      edge = fn ip -> put_req_header(conn, "cf-connecting-ip", ip) end
      limit = EngramWeb.HealthController.public_deep_limit()

      for _ <- 1..limit do
        assert edge.("203.0.113.7") |> get("/api/health/deep") |> json_response(200)
      end

      over = edge.("203.0.113.7") |> get("/api/health/deep")
      assert over.status == 429
      assert [_] = get_resp_header(over, "retry-after")
    end

    test "probes without the edge header are never limited", %{conn: conn} do
      for _ <- 1..(EngramWeb.HealthController.public_deep_limit() * 2) do
        assert conn |> get("/api/health/deep") |> json_response(200)
      end
    end
  end
end
