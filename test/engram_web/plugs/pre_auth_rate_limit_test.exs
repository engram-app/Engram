defmodule EngramWeb.Plugs.PreAuthRateLimitTest do
  @moduledoc """
  Tests for the limiter that defends the authenticated pipeline against
  401-loop attacks (engram-app/Engram#357 / engram-infra#361).

  Before Auth it counts REJECTED requests per client address and endpoint
  family; after Auth it counts every request per VERIFIED user. Nothing a
  client sends is a bucket key until Auth has verified it: an unsigned JWT
  `sub` or an API-key prefix once let every request mint its own bucket.
  """
  use EngramWeb.ConnCase, async: false

  import Plug.Conn

  alias EngramWeb.Plugs.PreAuthRateLimit

  @test_limit 5
  @period_ms 60_000

  setup_all do
    on_exit(fn ->
      Application.put_env(:engram, :pre_auth_rate_limit_override, nil)
    end)

    :ok
  end

  setup do
    Application.put_env(:engram, :pre_auth_rate_limit_override, @test_limit)
    EngramWeb.RateLimiter.reset_buckets!()
    :ok
  end

  # ---------------------------------------------------------------------------
  # Plug-level: the :ip phase with Auth's answer simulated
  # ---------------------------------------------------------------------------

  defp ip_phase(conn) do
    PreAuthRateLimit.call(conn, PreAuthRateLimit.init(limit: @test_limit, period: @period_ms))
  end

  # The plug, then Auth refusing the request (401).
  defp rejected(conn) do
    case ip_phase(conn) do
      %Plug.Conn{halted: true} = halted -> halted
      passed -> send_resp(passed, 401, "")
    end
  end

  # The plug, then a request Auth accepted.
  defp accepted(conn) do
    case ip_phase(conn) do
      %Plug.Conn{halted: true} = halted -> halted
      passed -> send_resp(passed, 200, "")
    end
  end

  defp notes_conn(opts \\ []) do
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    path = Keyword.get(opts, :path, "/api/notes/foo.md")

    conn =
      :get
      |> Phoenix.ConnTest.build_conn(path, "")
      |> Map.put(:remote_ip, ip)

    case Keyword.get(opts, :auth) do
      nil -> conn
      header -> put_req_header(conn, "authorization", header)
    end
  end

  defp exhaust(opts \\ []), do: Enum.each(1..@test_limit, fn _ -> rejected(notes_conn(opts)) end)

  test "refuses an address once it has spent its budget of rejected requests" do
    exhaust()

    conn = ip_phase(notes_conn())
    assert conn.halted
    assert conn.status == 429
    assert ["rate_limited"] = get_resp_header(conn, "x-engram-error")
    assert [retry_after] = get_resp_header(conn, "retry-after")
    {retry_after_int, ""} = Integer.parse(retry_after)
    assert retry_after_int in 1..div(@period_ms, 1000)
    assert get_resp_header(conn, "x-ratelimit-limit") == [Integer.to_string(@test_limit)]
    assert get_resp_header(conn, "x-ratelimit-remaining") == ["0"]
  end

  test "allows the budget itself" do
    Enum.each(1..@test_limit, fn _ -> refute rejected(notes_conn()).status == 429 end)
  end

  test "accepted requests do not spend the address budget (a shared NAT keeps working)" do
    Enum.each(1..(@test_limit * 3), fn _ -> assert accepted(notes_conn()).status == 200 end)
    refute ip_phase(notes_conn()).halted
  end

  # The bypass this replaces: a fresh unsigned `sub` per request got a fresh
  # bucket, so the address limit never fired.
  test "unverified JWT subs and API-key prefixes share the address bucket" do
    for i <- 1..@test_limit do
      auth =
        if rem(i, 2) == 0,
          do: "Bearer #{make_unsigned_jwt(%{"sub" => "user_#{i}"})}",
          else: "Bearer engram_#{String.duplicate(Integer.to_string(i), 16)}"

      rejected(notes_conn(auth: auth))
    end

    conn = ip_phase(notes_conn(auth: "Bearer #{make_unsigned_jwt(%{"sub" => "fresh"})}"))
    assert conn.halted
    assert conn.status == 429
  end

  test "a huge unverified sub creates no key of its own" do
    big = String.duplicate("x", 100_000)
    exhaust(auth: "Bearer #{make_unsigned_jwt(%{"sub" => big})}")
    assert ip_phase(notes_conn()).status == 429
  end

  test "different addresses do not share buckets" do
    exhaust(ip: {10, 0, 0, 1})
    refute ip_phase(notes_conn(ip: {10, 0, 0, 2})).halted
  end

  test "addresses in one IPv6 /64 share a bucket" do
    exhaust(ip: {0x2001, 0xDB8, 1, 2, 0, 0, 0, 1})
    assert ip_phase(notes_conn(ip: {0x2001, 0xDB8, 1, 2, 0xAB, 0xCD, 0xEF, 1})).status == 429
    refute ip_phase(notes_conn(ip: {0x2001, 0xDB8, 1, 3, 0, 0, 0, 1})).halted
  end

  test "endpoint families have independent buckets" do
    exhaust(path: "/api/notes/a.md")
    refute ip_phase(notes_conn(path: "/api/search")).halted
  end

  test "a family is one bucket however its path is written" do
    Enum.each(1..@test_limit, fn i ->
      rejected(notes_conn(path: "/api/#{String.duplicate("/", i)}%6Eotes/a.md"))
    end)

    assert ip_phase(notes_conn()).status == 429
  end

  test "varying the trailing path within a family does not mint fresh buckets" do
    Enum.each(1..@test_limit, fn i -> rejected(notes_conn(path: "/api/notes/#{i}.md")) end)
    assert ip_phase(notes_conn(path: "/api/notes/new.md")).status == 429
  end

  test "spoofed x-forwarded-for does not bypass the address bucket" do
    Enum.each(1..@test_limit, fn i ->
      notes_conn() |> put_req_header("x-forwarded-for", "10.0.0.#{i}") |> rejected()
    end)

    conn = notes_conn() |> put_req_header("x-forwarded-for", "10.0.0.42") |> ip_phase()
    assert conn.status == 429
  end

  describe "client address via CF-Connecting-IP (trust enabled)" do
    setup do
      prev = Application.get_env(:engram, :trust_cf_connecting_ip)
      Application.put_env(:engram, :trust_cf_connecting_ip, true)
      on_exit(fn -> Application.put_env(:engram, :trust_cf_connecting_ip, prev) end)
      :ok
    end

    test "distinct CF-Connecting-IPs behind one socket IP get distinct buckets" do
      cf = fn ip -> notes_conn() |> put_req_header("cf-connecting-ip", ip) end
      Enum.each(1..@test_limit, fn _ -> rejected(cf.("203.0.113.10")) end)

      refute ip_phase(cf.("203.0.113.20")).halted
      assert ip_phase(cf.("203.0.113.10")).status == 429
    end
  end

  # ---------------------------------------------------------------------------
  # Plug-level: the :verified phase
  # ---------------------------------------------------------------------------

  describe "phase: :verified" do
    defp verified(conn, user_id) do
      conn
      |> assign(:current_user, %{id: user_id})
      |> PreAuthRateLimit.call(
        PreAuthRateLimit.init(phase: :verified, limit: @test_limit, period: @period_ms)
      )
    end

    test "counts every request per verified user and exposes the remaining budget" do
      Enum.each(1..@test_limit, fn _ -> refute verified(notes_conn(), "u1").halted end)
      conn = verified(notes_conn(), "u1")
      assert conn.status == 429

      fresh = verified(notes_conn(), "u2")
      refute fresh.halted

      assert get_resp_header(fresh, "x-ratelimit-remaining") == [
               Integer.to_string(@test_limit - 1)
             ]
    end

    test "one user on many addresses still has one bucket" do
      Enum.each(1..@test_limit, fn i -> verified(notes_conn(ip: {10, 0, 0, i}), "u1") end)
      assert verified(notes_conn(ip: {10, 9, 9, 9}), "u1").status == 429
    end

    test "is a no-op without a verified user" do
      conn = PreAuthRateLimit.call(notes_conn(), PreAuthRateLimit.init(phase: :verified))
      refute conn.halted
    end
  end

  # ---------------------------------------------------------------------------
  # Router: the plug really runs before Auth on the authenticated pipeline
  # ---------------------------------------------------------------------------

  describe "router pipeline, 401-loop defense" do
    test "rejected requests spend the budget, then the address is refused before Auth" do
      for i <- 1..@test_limit do
        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer #{make_unsigned_jwt(%{"sub" => "s#{i}"})}")
          |> get("/api/notes/foo.md")

        assert conn.status == 401
      end

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer garbage")
        |> get("/api/notes/foo.md")

      assert conn.status == 429
      assert [_retry] = get_resp_header(conn, "retry-after")
    end

    test "authenticated requests carry the verified user's budget", %{conn: conn} do
      %{conn: conn} = authed_api_conn(%{conn: conn})
      resp = get(conn, "/api/tags")
      assert get_resp_header(resp, "x-ratelimit-limit") == [Integer.to_string(@test_limit)]

      assert get_resp_header(resp, "x-ratelimit-remaining") == [
               Integer.to_string(@test_limit - 1)
             ]
    end
  end

  # A JWT-shaped string (header.payload.signature) that is NOT signed: the
  # plug must never key on its claims.
  defp make_unsigned_jwt(claims) do
    header = Base.url_encode64(Jason.encode!(%{"alg" => "none", "typ" => "JWT"}), padding: false)
    payload = Base.url_encode64(Jason.encode!(claims), padding: false)
    "#{header}.#{payload}.signature"
  end
end
