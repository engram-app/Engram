defmodule Engram.Auth.Providers.ClerkTest do
  use Engram.DataCase, async: false

  import Mox

  alias Engram.Auth.Providers.Clerk

  setup :verify_on_exit!

  setup do
    {_bypass, jwks_url} = Engram.ClerkHelpers.start_jwks_server()

    prev_url = Application.get_env(:engram, :clerk_jwks_url)
    prev_issuer = Application.get_env(:engram, :clerk_issuer)

    Application.put_env(:engram, :clerk_jwks_url, jwks_url)
    Application.put_env(:engram, :clerk_issuer, Engram.ClerkHelpers.issuer())

    start_supervised!({Engram.Auth.ClerkStrategy, time_interval: 60_000, first_fetch_sync: true})

    on_exit(fn ->
      if prev_url,
        do: Application.put_env(:engram, :clerk_jwks_url, prev_url),
        else: Application.delete_env(:engram, :clerk_jwks_url)

      if prev_issuer,
        do: Application.put_env(:engram, :clerk_issuer, prev_issuer),
        else: Application.delete_env(:engram, :clerk_issuer)
    end)

    :ok
  end

  describe "verify_token/1" do
    test "returns external_id and email from valid Clerk JWT" do
      claims = Engram.ClerkHelpers.clerk_claims("clerk_user_abc", email: "clerk@example.com")
      token = Engram.ClerkHelpers.sign_clerk_jwt(claims)

      assert {:ok, %{external_id: "clerk_user_abc", email: "clerk@example.com"}} =
               Clerk.verify_token(token)
    end

    @tag capture_log: true
    test "rejects expired JWT" do
      claims = Engram.ClerkHelpers.clerk_claims("clerk_exp", exp: :os.system_time(:second) - 60)
      token = Engram.ClerkHelpers.sign_clerk_jwt(claims)

      assert {:error, _reason} = Clerk.verify_token(token)
    end

    @tag capture_log: true
    test "rejects invalid token" do
      assert {:error, _reason} = Clerk.verify_token("garbage")
    end
  end

  # tenancy L3 / auth L2: a Clerk token links a pre-existing account with no
  # Clerk id only when the token says the email is verified.
  describe "resolve_user/1 email linking" do
    defp identity(sub, claims_extra) do
      claims =
        sub
        |> Engram.ClerkHelpers.clerk_claims(email: "legacy-link@example.com")
        |> Map.merge(claims_extra)

      {:ok, identity} = claims |> Engram.ClerkHelpers.sign_clerk_jwt() |> Clerk.verify_token()
      identity
    end

    test "a verified email links the unbound row" do
      user = insert(:user, email: "legacy-link@example.com", external_id: nil)

      assert {:ok, linked} = Clerk.resolve_user(identity("clerk_ok", %{"email_verified" => true}))
      assert linked.id == user.id
    end

    # The prod session template carries `email` only (docs/context/
    # clerk-instance-swap-gaps.md), so an absent claim must not lock a legacy
    # account out: Clerk's Backend API is asked instead, once, on this branch.
    test "email_verified missing links when Clerk vouches for the same address" do
      user = insert(:user, email: "legacy-link@example.com", external_id: nil)

      expect(Engram.Auth.Clerk.ApiMock, :verified_primary_email, fn "clerk_ask" ->
        {:ok, "Legacy-Link@example.com"}
      end)

      assert {:ok, linked} = Clerk.resolve_user(identity("clerk_ask", %{}))
      assert linked.id == user.id
      assert linked.external_id == "clerk_ask"
    end

    for {label, answer} <- [
          {"has no verified primary email", {:error, :no_verified_primary_email}},
          {"verified a different address", {:ok, "someone-else@example.com"}},
          {"is unreachable", {:error, :timeout}}
        ] do
      test "email_verified missing does not link when Clerk #{label}" do
        user = insert(:user, email: "legacy-link@example.com", external_id: nil)
        answer = unquote(Macro.escape(answer))
        expect(Engram.Auth.Clerk.ApiMock, :verified_primary_email, fn _ -> answer end)

        assert {:error, :email_unverified} = Clerk.resolve_user(identity("clerk_no", %{}))
        assert Engram.Repo.reload!(user, skip_tenant_check: true).external_id == nil
      end
    end

    # A refused identity retries on every request (each sync call, each
    # socket connect). Without a cache each one is a Clerk Backend API call,
    # so one such account could spend the app's Clerk rate limit.
    test "a refused identity asks Clerk once, not once per request" do
      _user = insert(:user, email: "legacy-link@example.com", external_id: nil)

      expect(Engram.Auth.Clerk.ApiMock, :verified_primary_email, 1, fn _ ->
        {:error, {:http_error, 503}}
      end)

      for _ <- 1..5 do
        assert {:error, :email_unverified} = Clerk.resolve_user(identity("clerk_rpt", %{}))
      end
    end

    test "a new account never asks Clerk" do
      assert {:ok, user} = Clerk.resolve_user(identity("clerk_new", %{}))
      assert user.external_id == "clerk_new"
    end

    for {label, extra} <- [
          {"false", %{"email_verified" => false}},
          {"a string", %{"email_verified" => "true"}}
        ] do
      test "email_verified #{label} does not link the unbound row" do
        user = insert(:user, email: "legacy-link@example.com", external_id: nil)

        assert {:error, :email_unverified} =
                 Clerk.resolve_user(identity("clerk_no", unquote(Macro.escape(extra))))

        assert Engram.Repo.reload!(user, skip_tenant_check: true).external_id == nil
      end
    end
  end

  describe "supports_credentials?/0" do
    test "returns false" do
      assert Clerk.supports_credentials?() == false
    end
  end

  describe "authenticate_credentials/2" do
    test "returns not_supported" do
      assert {:error, :not_supported} = Clerk.authenticate_credentials("a@b.com", "pass")
    end
  end

  describe "register_user/3" do
    test "returns not_supported" do
      assert {:error, :not_supported} = Clerk.register_user("a@b.com", "pass", %{})
    end
  end
end
