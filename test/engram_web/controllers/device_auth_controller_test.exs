defmodule EngramWeb.DeviceAuthControllerTest do
  use EngramWeb.ConnCase, async: true

  import Ecto.Query

  alias Engram.Auth.{DeviceFlow, DeviceRefreshToken}
  alias Engram.Repo
  alias Engram.Vaults.WelcomeNote

  # Device approval is SESSION-only: it mints a device refresh token bound to
  # any vault the user owns (or a brand-new one via vault_id: "new"), so a
  # delegated credential approving its own device flow is privilege escalation.
  # `/api/auth/device` (start) is public and `/authorize` sits behind
  # `RequireSession`. Every real caller — the SPA and the e2e helpers — sends a
  # session token here; the API key this used to send was test convenience.
  defp create_authed_conn(%{conn: conn}) do
    user = insert(:user) |> ensure_external_id()
    {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)
    lift_api_rps_cap!(user)
    authed_conn = put_req_header(conn, "authorization", "Bearer #{token}")

    %{conn: conn, authed_conn: authed_conn, user: user}
  end

  describe "POST /api/auth/device (start flow)" do
    test "returns device_code, user_code, and verification_url", %{conn: conn} do
      conn = post(conn, "/api/auth/device", %{client_id: "test_client"})
      resp = json_response(conn, 200)

      assert is_binary(resp["device_code"])
      assert String.match?(resp["user_code"], ~r/^[A-Z2-9]{4}-[A-Z2-9]{4}$/)
      assert is_binary(resp["verification_url"])
      assert resp["verification_url"] =~ ~r{/link$}
      refute resp["verification_url"] =~ "/app/"
      assert resp["expires_in"] == 300
      assert resp["interval"] == 5
    end

    test "persists the optional device_name hint", %{conn: conn} do
      conn =
        post(conn, "/api/auth/device", %{client_id: "test_client", device_name: "todd-laptop"})

      resp = json_response(conn, 200)

      auth =
        Repo.get_by!(Engram.Auth.DeviceAuthorization, [device_code: resp["device_code"]],
          skip_tenant_check: true
        )

      assert auth.device_name == "todd-laptop"
    end

    test "persists optional vault_name on the authorization row", %{conn: conn} do
      reader = insert(:user)

      conn =
        post(conn, "/api/auth/device", %{client_id: "test_client", vault_name: "My Notes"})

      resp = json_response(conn, 200)
      assert DeviceFlow.view_pending_code(resp["user_code"], reader.id) == {:ok, "My Notes"}
    end

    test "ignores blank vault_name", %{conn: conn} do
      reader = insert(:user)
      conn = post(conn, "/api/auth/device", %{client_id: "test_client", vault_name: "   "})
      resp = json_response(conn, 200)
      assert DeviceFlow.view_pending_code(resp["user_code"], reader.id) == {:ok, nil}
    end

    test "truncates long vault_name to 100 chars", %{conn: conn} do
      reader = insert(:user)
      long = String.duplicate("a", 250)
      conn = post(conn, "/api/auth/device", %{client_id: "test_client", vault_name: long})
      resp = json_response(conn, 200)
      {:ok, stored} = DeviceFlow.view_pending_code(resp["user_code"], reader.id)
      assert String.length(stored) == 100
    end

    # vault_name is varchar(255). A grapheme cut keeps every codepoint of one
    # letter carrying 300 combining marks (301 codepoints), and the INSERT raised.
    test "cuts vault_name to 100 codepoints, not graphemes", %{conn: conn} do
      reader = insert(:user)
      name = "e" <> String.duplicate("\u0301", 300)
      conn = post(conn, "/api/auth/device", %{client_id: "test_client", vault_name: name})
      resp = json_response(conn, 200)
      {:ok, stored} = DeviceFlow.view_pending_code(resp["user_code"], reader.id)
      assert length(String.codepoints(stored)) == 100
    end

    # client_id is varchar(255) on this public endpoint and was never checked:
    # a longer value raised on INSERT (500).
    test "rejects a client_id over 255 codepoints", %{conn: conn} do
      conn = post(conn, "/api/auth/device", %{client_id: String.duplicate("a", 256)})
      assert json_response(conn, 422)["error"] == "failed to start device flow"
    end

    test "accepts a 255-character client_id", %{conn: conn} do
      conn = post(conn, "/api/auth/device", %{client_id: String.duplicate("a", 255)})
      assert is_binary(json_response(conn, 200)["device_code"])
    end
  end

  describe "POST /api/auth/device/authorize" do
    setup :create_authed_conn

    test "authorizes with valid user_code and vault", %{authed_conn: conn, user: user} do
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      conn =
        post(conn, "/api/auth/device/authorize", %{user_code: auth.user_code, vault_id: vault.id})

      assert %{"ok" => true} = json_response(conn, 200)
    end

    test "a request missing user_code or vault_id is a 400, not a 500", %{authed_conn: conn} do
      for params <- [%{vault_id: Ecto.UUID.generate()}, %{user_code: "AAAA-BBBB"}, %{label: "x"}] do
        conn = post(conn, "/api/auth/device/authorize", params)
        assert %{"error" => "invalid_request"} = json_response(conn, 400)
      end
    end

    test "stores the label and rejects an over-long one with 422", %{
      authed_conn: conn,
      user: user
    } do
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      bad =
        post(conn, "/api/auth/device/authorize", %{
          user_code: auth.user_code,
          vault_id: vault.id,
          label: String.duplicate("a", 121)
        })

      assert %{"error" => "invalid_label"} = json_response(bad, 422)

      ok =
        post(conn, "/api/auth/device/authorize", %{
          user_code: auth.user_code,
          vault_id: vault.id,
          label: "Work laptop"
        })

      assert %{"ok" => true} = json_response(ok, 200)

      assert Repo.get!(Engram.Auth.DeviceAuthorization, auth.id, skip_tenant_check: true).label ==
               "Work laptop"
    end

    # The plugin's live path hangs off this broadcast. Asserting it HERE and
    # not just in the channel test is the point: the channel test calls
    # notify_authorized/1 by hand, so deleting the call from the controller
    # left the whole suite green while every plugin fell back to the 30s poll.
    test "notifies the waiting device over its channel", %{authed_conn: conn, user: user} do
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      EngramWeb.Endpoint.subscribe("device:#{auth.device_code}")

      post(conn, "/api/auth/device/authorize", %{user_code: auth.user_code, vault_id: vault.id})

      assert_receive %Phoenix.Socket.Broadcast{event: "authorized", payload: payload}
      # The notification carries NOTHING: a broadcast fans out to every
      # subscriber, while the token exchange is single-use.
      assert payload == %{}
    end

    test "creates new vault when vault_id is 'new'", %{authed_conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      conn =
        post(conn, "/api/auth/device/authorize", %{
          user_code: auth.user_code,
          vault_id: "new",
          vault_name: "My New Vault"
        })

      assert %{"ok" => true, "vault_id" => vault_id} = json_response(conn, 200)
      assert {:ok, _} = Ecto.UUID.cast(vault_id)
    end

    # A linked vault is about to receive the vault on disk. A note already on the
    # server would turn the plugin's one-click first sync into a mixed preview.
    test "leaves a vault created by the link empty", %{
      authed_conn: conn,
      user: user
    } do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      conn =
        post(conn, "/api/auth/device/authorize", %{
          user_code: auth.user_code,
          vault_id: "new",
          vault_name: "Linked Vault"
        })

      assert %{"vault_id" => vault_id} = json_response(conn, 200)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault} = Engram.Vaults.get_vault(user, vault_id)
      assert {:error, :not_found} = Engram.Notes.get_note(user, vault, WelcomeNote.path())
    end

    test "rejects non-uuid vault_id with 400", %{authed_conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      conn =
        post(conn, "/api/auth/device/authorize", %{
          user_code: auth.user_code,
          vault_id: "not-a-uuid"
        })

      assert %{"error" => "invalid_vault_id"} = json_response(conn, 400)
    end

    test "accepts a well-formed uuid vault_id", %{authed_conn: conn, user: user} do
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      conn =
        post(conn, "/api/auth/device/authorize", %{
          user_code: auth.user_code,
          vault_id: vault.id
        })

      assert %{"ok" => true} = json_response(conn, 200)
    end

    test "rejects invalid user_code", %{authed_conn: conn} do
      conn =
        post(conn, "/api/auth/device/authorize", %{
          user_code: "XXXX-YYYY",
          vault_id: Ecto.UUID.generate()
        })

      assert json_response(conn, 404)
    end

    test "rejects unauthenticated request", %{conn: conn} do
      conn =
        post(conn, "/api/auth/device/authorize", %{
          user_code: "XXXX-YYYY",
          vault_id: Ecto.UUID.generate()
        })

      assert json_response(conn, 401)
    end
  end

  describe "POST /api/auth/device/token (poll)" do
    test "returns authorization_pending for pending code", %{conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      conn = post(conn, "/api/auth/device/token", %{device_code: auth.device_code})
      # RFC 8628 §3.5: authorization_pending is a 400 with the error in the
      # body. 428 "Precondition Required" was never part of the device flow.
      assert %{"error" => "authorization_pending"} = json_response(conn, 400)
    end

    test "returns tokens for authorized code", %{conn: conn} do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)

      conn = post(conn, "/api/auth/device/token", %{device_code: auth.device_code})
      resp = json_response(conn, 200)

      assert is_binary(resp["access_token"])
      assert String.starts_with?(resp["refresh_token"], "engram_rt_")
      assert resp["vault_id"] == vault.id
      assert resp["user_email"] == user.email
      assert resp["expires_in"] == Engram.Token.ttl_seconds()
    end

    test "returns expired for consumed code", %{conn: conn} do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, _} = DeviceFlow.exchange_device_code(auth.device_code)

      conn = post(conn, "/api/auth/device/token", %{device_code: auth.device_code})
      assert %{"error" => "expired_or_invalid"} = json_response(conn, 410)
    end
  end

  defp refresh(conn, params), do: post(conn, "/api/auth/token/refresh", params)

  defp next_token, do: Engram.Crypto.OneTimeToken.raw(prefix: "engram_rt_")

  defp signed_in_device do
    user = insert(:user)
    vault = insert(:vault, user: user)
    {:ok, auth} = DeviceFlow.start_device_flow("client_1")
    {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
    {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)

    [family_id] =
      Repo.all(
        from(rt in DeviceRefreshToken, where: rt.user_id == ^user.id, select: rt.family_id)
      )

    %{refresh_token: tokens.refresh_token, family_id: family_id}
  end

  # As if the family's replaced tokens were replaced `seconds` ago.
  defp age_revoked(family_id, seconds) do
    at = DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.truncate(:second)

    Repo.update_all(
      from(rt in DeviceRefreshToken,
        where: rt.family_id == ^family_id and not is_nil(rt.revoked_at)
      ),
      set: [revoked_at: at]
    )
  end

  defp family_rows(family_id) do
    Repo.aggregate(from(rt in DeviceRefreshToken, where: rt.family_id == ^family_id), :count)
  end

  defp live_tokens(family_id) do
    from(rt in DeviceRefreshToken, where: rt.family_id == ^family_id and is_nil(rt.revoked_at))
    |> Repo.aggregate(:count)
  end

  describe "POST /api/auth/token/refresh" do
    test "returns new token pair", %{conn: conn} do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)

      conn = post(conn, "/api/auth/token/refresh", %{refresh_token: tokens.refresh_token})
      resp = json_response(conn, 200)

      assert is_binary(resp["access_token"])
      assert is_binary(resp["refresh_token"])
      assert resp["refresh_token"] != tokens.refresh_token
      assert resp["expires_in"] == Engram.Token.ttl_seconds()
    end

    test "rejects a refresh token reused after the grace window", %{conn: conn} do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)

      # Age the revocation past the grace window so reuse is genuinely rejected.
      stale = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        [set: [revoked_at: stale]],
        skip_tenant_check: true
      )

      conn = post(conn, "/api/auth/token/refresh", %{refresh_token: tokens.refresh_token})
      assert json_response(conn, 401)
    end

    test "a reuse breach revokes the family so the current token also 401s", %{conn: conn} do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, current} = DeviceFlow.refresh_access_token(tokens.refresh_token)

      # Age the old token's revocation past the leeway so replay is a breach.
      stale = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        [set: [revoked_at: stale]],
        skip_tenant_check: true
      )

      # Replay triggers the breach.
      breach = post(conn, "/api/auth/token/refresh", %{refresh_token: tokens.refresh_token})
      assert json_response(breach, 401)

      # The current, previously-valid token is now rejected too.
      after_breach =
        post(conn, "/api/auth/token/refresh", %{refresh_token: current.refresh_token})

      assert json_response(after_breach, 401)
    end

    # #3236: the plugin saves its next token first, so a lost reply is a repeat.
    test "adopts next_refresh_token and answers the same pair again past the window",
         %{conn: conn} do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
      next = Engram.Crypto.OneTimeToken.raw(prefix: "engram_rt_")
      pair = %{refresh_token: tokens.refresh_token, next_refresh_token: next}

      first = conn |> post("/api/auth/token/refresh", pair) |> json_response(200)
      assert first["refresh_token"] == next

      stale = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        [set: [revoked_at: stale]],
        skip_tenant_check: true
      )

      again = conn |> post("/api/auth/token/refresh", pair) |> json_response(200)
      assert again["refresh_token"] == next
      assert again |> Map.keys() |> Enum.sort() == ~w(access_token expires_in refresh_token)
    end

    # Plugins from before #3236 send `refresh_token` only.
    test "an old plugin: chain of refreshes, retry inside 30 s, replay past it ends the sign-in",
         %{conn: conn} do
      %{refresh_token: first, family_id: family_id} = signed_in_device()

      chain =
        Enum.scan(1..3, first, fn _, token ->
          resp = conn |> refresh(%{refresh_token: token}) |> json_response(200)
          assert {:ok, %{"dfid" => ^family_id}} = Engram.Accounts.verify_jwt(resp["access_token"])
          resp["refresh_token"]
        end)

      assert length(Enum.uniq([first | chain])) == 4
      [_, replaced, current] = chain

      # Inside the window: a new sibling, and the current token still works.
      age_revoked(family_id, 25)
      retry = conn |> refresh(%{refresh_token: replaced}) |> json_response(200)
      sibling = retry["refresh_token"]
      assert sibling not in [first | chain]
      assert live_tokens(family_id) == 2

      # Past it: the whole sign-in ends.
      age_revoked(family_id, 31)
      assert conn |> refresh(%{refresh_token: replaced}) |> json_response(401)
      assert family_rows(family_id) == 0

      for token <- [current, sibling] do
        assert conn |> refresh(%{refresh_token: token}) |> json_response(401)
      end
    end

    test "a stolen old token with the attacker's own next past 30 s ends the sign-in",
         %{conn: conn} do
      %{refresh_token: old, family_id: family_id} = signed_in_device()
      victim = conn |> refresh(%{refresh_token: old}) |> json_response(200)
      age_revoked(family_id, 31)

      planted = next_token()
      attack = %{refresh_token: old, next_refresh_token: planted}
      assert conn |> refresh(attack) |> json_response(401)
      assert family_rows(family_id) == 0

      assert conn |> refresh(%{refresh_token: victim["refresh_token"]}) |> json_response(401)
      # Not usable alone, as a pair, or as the old half of a new pair.
      assert conn |> refresh(%{refresh_token: planted}) |> json_response(401)
      assert conn |> refresh(attack) |> json_response(401)

      assert conn
             |> refresh(%{refresh_token: planted, next_refresh_token: next_token()})
             |> json_response(401)

      assert family_rows(family_id) == 0
    end

    # The leeway forks the family for `old` alone too; naming the child adds
    # nothing, and a later replay of `old` still ends both branches.
    test "a stolen old token inside 30 s gets one child, with or without its own next",
         %{conn: conn} do
      for next <- [nil, next_token()] do
        %{refresh_token: old, family_id: family_id} = signed_in_device()
        victim = conn |> refresh(%{refresh_token: old}) |> json_response(200)

        attack = %{refresh_token: old, next_refresh_token: next}
        thief = conn |> refresh(attack) |> json_response(200)
        assert live_tokens(family_id) == 2

        age_revoked(family_id, 31)
        assert conn |> refresh(%{refresh_token: old}) |> json_response(401)

        for %{"refresh_token" => token} <- [victim, thief] do
          assert conn |> refresh(%{refresh_token: token}) |> json_response(401)
        end
      end
    end

    # Shipped plugins read a 400 as a final sign-out.
    test "a malformed next_refresh_token is ignored, never a 400", %{conn: conn} do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)

      Enum.reduce(["nope", 7, %{"a" => 1}, nil], tokens.refresh_token, fn next, old ->
        resp =
          conn
          |> post("/api/auth/token/refresh", %{refresh_token: old, next_refresh_token: next})
          |> json_response(200)

        assert "engram_rt_" <> _ = resp["refresh_token"]
        resp["refresh_token"]
      end)
    end

    test "next_refresh_token is filtered from logged params, metadata and Sentry" do
      secret = "engram_rt_NEXTSECRET"

      refute inspect(Phoenix.Logger.filter_values(%{"next_refresh_token" => secret})) =~ secret

      event = %{level: :info, msg: {:string, "x"}, meta: %{next_refresh_token: secret}}
      refute inspect(Engram.Logger.RedactFilter.filter(event, [])) =~ secret

      sentry =
        Engram.Sentry.Scrubber.scrub(%Sentry.Event{
          event_id: "e",
          timestamp: "t",
          extra: %{next_refresh_token: secret, nested: %{"next_refresh_token" => secret}}
        })

      refute inspect(sentry) =~ secret
    end
  end
end
