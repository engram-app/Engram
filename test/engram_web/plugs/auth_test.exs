defmodule EngramWeb.Plugs.AuthTest do
  use EngramWeb.ConnCase, async: false

  alias Engram.Accounts
  alias Engram.Auth.Providers.Local
  alias Engram.Test.LogCapture
  alias EngramWeb.Plugs.Auth

  setup do
    user = insert(:user)
    {:ok, raw_key, _api_key} = Accounts.create_api_key(user, "test")

    %{user: user, raw_key: raw_key}
  end

  # Counts `Accounts.grant_claims/1` calls made by THIS process inside `fun`.
  # A separate collector is the tracer: trace messages are not delivered to
  # the traced process itself.
  defp trace_grant_claims(fun) do
    mfa = {Engram.Accounts, :grant_claims, 1}
    # A pattern set on a module not loaded yet matches nothing.
    Code.ensure_loaded!(Engram.Accounts)
    test = self()

    collector =
      spawn_link(fn ->
        count = fn count, n ->
          receive do
            {:trace, ^test, :call, {Engram.Accounts, :grant_claims, _}} -> count.(count, n + 1)
            {:done, from} -> send(from, {:grant_claims_calls, n})
          end
        end

        count.(count, 0)
      end)

    # `Engram.Crypto` marks a process that touched key material `:sensitive`,
    # which suppresses call tracing: a silent zero. Cleared for the trace.
    Process.flag(:sensitive, false)
    :erlang.trace_pattern(mfa, true, [:global])
    :erlang.trace(self(), true, [:call, {:tracer, collector}])

    try do
      fun.()
    after
      :erlang.trace(self(), false, [:call])
      :erlang.trace_pattern(mfa, false, [:global])
    end

    # Trace messages are delivered asynchronously: wait until every one this
    # process generated has reached the collector.
    ref = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^ref}
    send(collector, {:done, self()})
    assert_receive {:grant_claims_calls, n}
    n
  end

  # Self-host: an OAuth access token resolves as a provider JWT there, so its
  # grant IS read (and a revoked one refused).
  test "reads a local-provider JWT as an OAuth grant", %{user: user} do
    user = ensure_external_id(user)
    {:ok, token} = Local.issue_access_token(user.external_id, user.email)

    calls =
      trace_grant_claims(fn ->
        conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> Auth.call([])
        refute conn.halted
      end)

    assert calls == 1
  end

  # A raw API key carries no grant: Auth says so (`grant_claims: :error`), so
  # `OAuthScopeEnforce` does not try to verify the key as a JWT.
  test "an API key is never read as an OAuth grant", %{raw_key: raw_key} do
    calls =
      trace_grant_claims(fn ->
        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer #{raw_key}")
          |> Auth.call([])

        assert conn.assigns.grant_claims == :error

        conn = EngramWeb.Plugs.OAuthScopeEnforce.call(conn, [])
        refute conn.halted
      end)

    assert calls == 0
  end

  test "authenticates with valid API key", %{user: user, raw_key: raw_key} do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{raw_key}")
      |> Auth.call([])

    assert conn.assigns.current_user.id == user.id
    refute conn.halted
  end

  test "preloads the subscription assoc when billing is enabled", %{user: user, raw_key: raw_key} do
    prev_enabled = Application.get_env(:engram, :billing_enabled)
    Application.put_env(:engram, :billing_enabled, true)
    on_exit(fn -> Application.put_env(:engram, :billing_enabled, prev_enabled) end)

    insert(:subscription, user: user, tier: "pro", status: "active")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{raw_key}")
      |> Auth.call([])

    sub = conn.assigns.current_user.subscription
    refute match?(%Ecto.Association.NotLoaded{}, sub)
    assert sub.tier == "pro"
  end

  # #1758 raised the #1211 round-trip budgets in SyncControllerTest and
  # VaultTreeControllerTest by exactly one, for this plug's scoped subscription
  # preload. Pinning it at ONE block keeps a second block from quietly eating
  # that headroom.
  test "the subscription preload opens exactly one with_tenant block", %{
    user: user,
    raw_key: raw_key
  } do
    prev_enabled = Application.get_env(:engram, :billing_enabled)
    Application.put_env(:engram, :billing_enabled, true)
    on_exit(fn -> Application.put_env(:engram, :billing_enabled, prev_enabled) end)

    insert(:subscription, user: user, tier: "pro", status: "active")

    # A key used within the hour, as nearly every request's is: its hourly
    # last_used stamp is a block of its own (ApiKeyLastUsedTest), not this one.
    {:ok, _, _} = Engram.Accounts.validate_api_key(raw_key)

    # Cold subscription cache, stated: a warm one opens no block at all.
    Engram.DataCase.clear_request_caches()

    enters =
      Engram.TenantQueryCounter.count_tenant_enters(fn ->
        build_conn()
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> Auth.call([])
      end)

    assert length(enters) == 1,
           "expected the auth plug to open exactly 1 with_tenant block, got " <>
             "#{length(enters)}: #{inspect(enters)}"
  end

  test "does not preload the subscription in self-host mode (billing disabled)", %{
    user: user,
    raw_key: raw_key
  } do
    # Self-host turns BOTH flags off (config/runtime.exs: neither a Clerk
    # provider nor a Paddle key). Either one alone still needs the row.
    prev_enabled = Application.get_env(:engram, :billing_enabled)
    prev_enforced = Application.get_env(:engram, :limits_enforced)
    Application.put_env(:engram, :billing_enabled, false)
    Application.put_env(:engram, :limits_enforced, false)

    on_exit(fn ->
      Application.put_env(:engram, :billing_enabled, prev_enabled)
      Application.put_env(:engram, :limits_enforced, prev_enforced)
    end)

    insert(:subscription, user: user, tier: "pro", status: "active")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{raw_key}")
      |> Auth.call([])

    assert match?(%Ecto.Association.NotLoaded{}, conn.assigns.current_user.subscription)
  end

  test "authenticates with valid local JWT" do
    Application.put_env(:engram, :auth_provider, :local)

    on_exit(fn -> Application.put_env(:engram, :auth_provider, :local) end)

    {:ok, %{external_id: ext_id}} =
      Local.register_user("plugtest@example.com", "StrongPass123!", %{})

    {:ok, token} = Local.issue_access_token(ext_id, "plugtest@example.com")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> Auth.call([])

    assert conn.assigns.current_user.external_id == ext_id
    refute conn.halted
  end

  # The Auth plug's 3rd-tuple branch (`{:ok, user, :internal_jwt}` →
  # assign(:current_auth_method)) is covered by
  # `Engram.Auth.TokenResolverTest` end-to-end — that test sets up a
  # Clerk bypass so the fallback path actually fires. Reproducing the
  # bypass here just to assert one assign would duplicate ~30 lines of
  # provider setup. The plug's `case` branch is a literal pattern
  # match; the contract on the TokenResolver side is the thing that
  # needs locking.

  test "rejects missing auth header" do
    conn =
      build_conn()
      |> Auth.call([])

    assert conn.status == 401
    assert conn.halted
  end

  test "rejects invalid API key" do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer engram_invalid")
      |> Auth.call([])

    assert conn.status == 401
    assert conn.halted
  end

  test "rejects invalid JWT" do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer not.a.jwt")
      |> Auth.call([])

    assert conn.status == 401
    assert conn.halted
  end

  describe "401 logging" do
    setup do
      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)
      :ok
    end

    test "logs claim_invalid:exp when access token is expired" do
      claims = %{
        "user_id" => 1,
        "iss" => "engram",
        "aud" => "engram",
        "exp" => Joken.current_time() - 60
      }

      signer = Joken.Signer.create("HS256", Application.get_env(:joken, :default_signer))
      {:ok, expired_token} = Joken.Signer.sign(claims, signer)

      {conn, events} =
        LogCapture.with_events(fn ->
          build_conn()
          |> put_req_header("authorization", "Bearer #{expired_token}")
          |> Auth.call([])
        end)

      # RFC 6750 §3.1: an expired token is `invalid_token`, so the client refreshes.
      assert conn.status == 401
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ ~s(error="invalid_token")

      assert Enum.any?(events, fn e ->
               match?({:string, "auth rejected"}, e.msg) and
                 e.meta[:reason] == "claim_invalid:exp"
             end),
             "expected an auth-rejected event with reason=claim_invalid:exp, got: #{inspect(events)}"
    end

    test "logs no_auth when authorization header is missing" do
      {_conn, events} =
        LogCapture.with_events(fn ->
          build_conn() |> Auth.call([])
        end)

      assert Enum.any?(events, fn e ->
               match?({:string, "auth rejected"}, e.msg) and e.meta[:reason] == "no_auth"
             end),
             "expected an auth-rejected event with reason=no_auth, got: #{inspect(events)}"
    end

    # request_path is redacted, so without this Loki cannot tell an MCP
    # client's protocol-normal 401 (Codex retrying before login, directory
    # bots) from a wedged plugin; the no-auth-storm alert fired 56x/week on it.
    test "tags the rejection surface so MCP 401s are separable" do
      {_conn, events} =
        LogCapture.with_events(fn ->
          %{build_conn() | request_path: "/api/mcp"} |> Auth.call([])
        end)

      assert Enum.find(events, &match?({:string, "auth rejected"}, &1.msg)).meta[:surface] ==
               "mcp"

      {_conn, events} =
        LogCapture.with_events(fn ->
          %{build_conn() | request_path: "/api/folders"} |> Auth.call([])
        end)

      assert Enum.find(events, &match?({:string, "auth rejected"}, &1.msg)).meta[:surface] ==
               "api"
    end

    test "auth rejection ships to Loki with category :auth at :warning" do
      {_conn, events} =
        LogCapture.with_events(fn ->
          build_conn() |> Auth.call([])
        end)

      auth_event = Enum.find(events, &match?({:string, "auth rejected"}, &1.msg))
      assert auth_event, "expected an 'auth rejected' event"

      assert auth_event.level == :warning
      assert auth_event.meta[:category] == :auth
      assert auth_event.meta[:loki_ship] == true
    end

    test "scrubs request_path metadata via the global redact filter" do
      sentinel = "/api/notes/secret-folder/XYZZYZ-LOGTEST-confidential.md"

      {_conn, events} =
        LogCapture.with_events(fn ->
          conn = build_conn()
          %{conn | request_path: sentinel} |> Auth.call([])
        end)

      auth_event = Enum.find(events, &match?({:string, "auth rejected"}, &1.msg))
      assert auth_event, "expected an 'auth rejected' event"

      assert auth_event.meta[:request_path] == "[REDACTED]",
             "expected request_path to be redacted by the primary filter, got: #{inspect(auth_event.meta)}"

      refute auth_event.meta |> inspect() =~ "XYZZYZ-LOGTEST"
    end
  end

  test "returns 401 for JWT referencing deleted user" do
    user = insert(:user)
    jwt = Accounts.generate_jwt(user)

    # Delete the user directly from the DB
    Engram.Repo.delete(user, skip_tenant_check: true)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{jwt}")
      |> Auth.call([])

    assert conn.status == 401
    assert conn.halted
  end

  describe "Clerk JWT authentication" do
    setup do
      {bypass, jwks_url} = Engram.ClerkHelpers.start_jwks_server()

      prev_provider = Application.get_env(:engram, :auth_provider)

      Application.put_env(:engram, :clerk_jwks_url, jwks_url)
      Application.put_env(:engram, :clerk_issuer, Engram.ClerkHelpers.issuer())
      Application.put_env(:engram, :auth_provider, :clerk)

      start_supervised!(
        {Engram.Auth.ClerkStrategy, time_interval: 60_000, first_fetch_sync: true}
      )

      on_exit(fn ->
        Application.delete_env(:engram, :clerk_jwks_url)
        Application.delete_env(:engram, :clerk_issuer)
        Application.put_env(:engram, :auth_provider, prev_provider || :local)
      end)

      %{bypass: bypass}
    end

    test "authenticates with valid Clerk JWT and creates user" do
      claims =
        Engram.ClerkHelpers.clerk_claims("clerk_new_user", email: "clerktest@example.com")

      token = Engram.ClerkHelpers.sign_clerk_jwt(claims)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> Auth.call([])

      refute conn.halted
      assert conn.assigns.current_user.external_id == "clerk_new_user"
      assert conn.assigns.current_user.email == "clerktest@example.com"
    end

    # A Clerk token is RS256 and never ours, so reading it as an OAuth grant
    # (`Accounts.grant_claims/1`, an HS256 verify) can only fail: it is
    # skipped. Traced on this process, which runs the plug; the self-host
    # control below proves the trace sees the call when it happens.
    test "does not read a Clerk JWT as an OAuth grant" do
      token =
        "clerk_no_grant"
        |> Engram.ClerkHelpers.clerk_claims(email: "nogrant@example.com")
        |> Engram.ClerkHelpers.sign_clerk_jwt()

      calls =
        trace_grant_claims(fn ->
          conn =
            build_conn() |> put_req_header("authorization", "Bearer #{token}") |> Auth.call([])

          refute conn.halted
        end)

      assert calls == 0
    end

    test "authenticates with Clerk JWT and finds existing user by external_id" do
      user = insert(:user, email: "existing_clerk@test.com")

      user
      |> Ecto.Changeset.change(%{external_id: "clerk_existing"})
      |> Engram.Repo.update!(skip_tenant_check: true)

      claims =
        Engram.ClerkHelpers.clerk_claims("clerk_existing", email: "existing_clerk@test.com")

      token = Engram.ClerkHelpers.sign_clerk_jwt(claims)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> Auth.call([])

      refute conn.halted
      assert conn.assigns.current_user.id == user.id
    end

    @tag capture_log: true
    test "403s a Clerk JWT whose email belongs to a user bound to another Clerk id" do
      user = insert(:user, email: "victim@test.com", external_id: "clerk_victim")

      assert_account_conflict(clerk_conn("clerk_other_instance", "victim@test.com"))
      assert Engram.Repo.reload!(user, skip_tenant_check: true).external_id == "clerk_victim"
    end

    # #2893. 401, not the 403 conflict: the session itself is over.
    @tag capture_log: true
    test "401s a Clerk JWT that outlived its deleted account, and creates no user" do
      Engram.Accounts.DeletedIdentities.record!("clerk_deleted")

      conn = clerk_conn("clerk_deleted", "deleted@test.com")

      assert conn.status == 401
      assert conn.halted

      assert {:error, :user_not_found} =
               Engram.Accounts.find_by_external_id("clerk_deleted")
    end

    # Was a 500: the normalized-email unique violation came back as a raw
    # changeset and format_reason/1 had no clause for it.
    @tag capture_log: true
    test "403s a Clerk JWT whose email is an alias of another user's" do
      user =
        insert(:user,
          email: "me.foo@gmail.com",
          normalized_email: "mefoo@gmail.com",
          external_id: "clerk_alias_owner"
        )

      assert_account_conflict(clerk_conn("clerk_alias_new", "Me.Foo+x@gmail.com"))
      assert Engram.Repo.reload!(user, skip_tenant_check: true).external_id == "clerk_alias_owner"
    end

    # Was a 500: the exact email compare missed the row, the insert hit the
    # case-insensitive index.
    #
    # The token has no `email_verified` claim, like the prod session template,
    # so linking asks Clerk for the verified primary email.
    test "links an unbound row whose email differs only in case" do
      user = insert(:user, email: "Mixed.Case@Test.com", external_id: nil)

      Mox.expect(Engram.Auth.Clerk.ApiMock, :verified_primary_email, fn "clerk_mixed_case" ->
        {:ok, "mixed.case@test.com"}
      end)

      conn = clerk_conn("clerk_mixed_case", "mixed.case@test.com")

      refute conn.halted
      assert conn.assigns.current_user.id == user.id
    end

    @tag capture_log: true
    test "rejects invalid Clerk JWT" do
      # Sign with wrong key
      other_jwk = JOSE.JWK.generate_key({:rsa, 2048})
      jws = %{"alg" => "RS256", "kid" => "bad-key"}
      claims = Engram.ClerkHelpers.clerk_claims("bad_user")

      {_alg, token} =
        JOSE.JWK.sign(Jason.encode!(claims), jws, other_jwk)
        |> JOSE.JWS.compact()

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> Auth.call([])

      assert conn.status == 401
      assert conn.halted
    end
  end

  # An account conflict is not a bad token: no `invalid_token` bearer error,
  # or OAuth clients refresh and retry forever. 403 with a code the SPA reads.
  defp assert_account_conflict(conn) do
    assert conn.status == 403
    assert conn.halted
    assert Jason.decode!(conn.resp_body) == %{"error" => "account_conflict"}
    assert get_resp_header(conn, "www-authenticate") == []
    refute Map.has_key?(conn.assigns, :bearer_error)
  end

  defp clerk_conn(clerk_id, email) do
    token =
      clerk_id
      |> Engram.ClerkHelpers.clerk_claims(email: email)
      |> Engram.ClerkHelpers.sign_clerk_jwt()

    build_conn() |> put_req_header("authorization", "Bearer #{token}") |> Auth.call([])
  end
end
