defmodule Engram.AccountsTest do
  use Engram.DataCase, async: true

  alias Engram.Accounts

  describe "API keys" do
    setup do
      user = insert(:user)
      %{user: user}
    end

    test "create_api_key returns raw key with engram_ prefix", %{user: user} do
      assert {:ok, raw_key, api_key} = Accounts.create_api_key(user, "test key")
      assert String.starts_with?(raw_key, "engram_")
      assert api_key.name == "test key"
      assert api_key.user_id == user.id
    end

    test "validate_api_key finds key by hash", %{user: user} do
      {:ok, raw_key, _api_key} = Accounts.create_api_key(user, "validate test")
      assert {:ok, found_user, _api_key} = Accounts.validate_api_key(raw_key)
      assert found_user.id == user.id
    end

    test "validate_api_key rejects invalid key" do
      assert {:error, :invalid_key} = Accounts.validate_api_key("engram_bogus")
    end

    test "list_api_keys returns user's keys", %{user: user} do
      Accounts.create_api_key(user, "key1")
      Accounts.create_api_key(user, "key2")
      keys = Accounts.list_api_keys(user)
      assert length(keys) == 2
    end

    test "revoke_api_key deletes the key", %{user: user} do
      {:ok, _raw, api_key} = Accounts.create_api_key(user, "to revoke")
      assert :ok = Accounts.revoke_api_key(user, api_key.id)
      assert Accounts.list_api_keys(user) == []
    end

    test "revoke_api_key force-disconnects live sockets for the user", %{user: user} do
      {:ok, _raw, api_key} = Accounts.create_api_key(user, "to revoke + kick")
      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      assert :ok = Accounts.revoke_api_key(user, api_key.id)

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    end

    test "revoke_api_key does NOT broadcast disconnect when key not found", %{user: user} do
      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      assert {:error, :not_found} = Accounts.revoke_api_key(user, Ecto.UUID.generate())

      refute_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}, 50
    end
  end

  describe "find_or_create_by_external_id/2" do
    test "returns existing user when external_id matches" do
      user = insert(:user, email: "existing@test.com")

      # Manually set external_id (simulating a previous Clerk login)
      user
      |> Ecto.Changeset.change(%{external_id: "clerk_user_abc"})
      |> Engram.Repo.update!(skip_tenant_check: true)

      assert {:ok, found} =
               Accounts.find_or_create_by_external_id("clerk_user_abc", %{
                 email: "existing@test.com"
               })

      assert found.id == user.id
      assert found.external_id == "clerk_user_abc"
    end

    test "links external_id to existing user matched by email" do
      user = insert(:user, email: "link@test.com")

      assert {:ok, linked} =
               Accounts.find_or_create_by_external_id("clerk_user_link", %{
                 email: "link@test.com",
                 email_verified: true
               })

      assert linked.id == user.id
      assert linked.external_id == "clerk_user_link"
    end

    # The email match uses `Accounts.where_email/2`, as password login does:
    # U+0130 folds to "i" + U+0307 in `Engram.Casefold` (the signup and
    # normalized_email identity) but to a plain "i" in Postgres lower().
    # lower() alone linked the token to the plain-"i" row.
    test "links the row whose signup fold matches a U+0130 email" do
      folded = insert(:user, email: "i̇nfo@test.com")
      _plain = insert(:user, email: "info@test.com")

      assert {:ok, linked} =
               Accounts.find_or_create_by_external_id("clerk_user_dotted", %{
                 email: "İnfo@test.com",
                 email_verified: true
               })

      assert linked.id == folded.id
      assert linked.external_id == "clerk_user_dotted"
    end

    # An unbound row is linked only when the provider vouches for the email
    # (`email_verified`). Otherwise whoever presents a token carrying that
    # address would take over the row and its vaults.
    for {label, attrs} <- [
          {"unverified", %{email_verified: false}},
          {"unstated", %{}},
          {"a non-boolean", %{email_verified: "true"}}
        ] do
      test "refuses to link an unbound row when the email is #{label}" do
        user = insert(:user, email: "legacy@test.com", external_id: nil)

        assert {:error, :email_unverified} =
                 Accounts.find_or_create_by_external_id(
                   "clerk_claimant",
                   Map.put(unquote(Macro.escape(attrs)), :email, "legacy@test.com")
                 )

        assert Engram.Repo.reload!(user, skip_tenant_check: true).external_id == nil
      end
    end

    test "an unverified email still signs in its own bound row and creates new ones" do
      user = insert(:user, email: "bound@test.com", external_id: "clerk_bound")

      assert {:ok, %{id: id}} =
               Accounts.find_or_create_by_external_id("clerk_bound", %{email: "bound@test.com"})

      assert id == user.id

      assert {:ok, %{external_id: "clerk_fresh"}} =
               Accounts.find_or_create_by_external_id("clerk_fresh", %{email: "fresh@test.com"})
    end

    test "refuses to relink a user that already has a different external_id" do
      user = insert(:user, email: "owned@test.com")

      user
      |> Ecto.Changeset.change(%{external_id: "clerk_original"})
      |> Engram.Repo.update!(skip_tenant_check: true)

      assert {:error, :external_id_conflict} =
               Accounts.find_or_create_by_external_id("clerk_attacker", %{
                 email: "owned@test.com"
               })

      assert Engram.Repo.reload!(user, skip_tenant_check: true).external_id == "clerk_original"
    end

    # Clerk blocks Gmail dot/plus aliases at sign-up, so this only happens if
    # that setting is off. The users_normalized_email_index is the backstop: the
    # insert's unique violation must come back as a reason the auth plug can
    # answer (403), not a raw changeset it crashes on (500).
    test "returns :account_conflict when the normalized email belongs to another user" do
      existing =
        insert(:user,
          email: "me.foo@gmail.com",
          normalized_email: "mefoo@gmail.com",
          external_id: "clerk_original"
        )

      assert {:error, :account_conflict} =
               Accounts.find_or_create_by_external_id("clerk_alias_dup", %{
                 email: "Me.Foo+spam@gmail.com"
               })

      assert Engram.Repo.reload!(existing, skip_tenant_check: true).external_id ==
               "clerk_original"
    end

    # users_email_lower_index is case-insensitive, so the email lookup must be
    # too: an exact compare missed the row and the insert hit the index.
    test "links an unbound row whose email differs only in case" do
      user = insert(:user, email: "Case.Only@Test.com", external_id: nil)

      assert {:ok, linked} =
               Accounts.find_or_create_by_external_id("clerk_case_only", %{
                 email: "case.only@test.com",
                 email_verified: true
               })

      assert linked.id == user.id
      assert linked.external_id == "clerk_case_only"
    end

    # Elixir's String.downcase and Postgres lower() fold some characters
    # differently (Turkish dotted I: "İ" -> "i̇" vs "i" or unchanged), so the
    # lookup lowers both sides in SQL, exactly as users_email_lower_index does.
    test "links an unbound row whose email differs in non-ASCII case only" do
      user = insert(:user, email: "İnci@test.com", external_id: nil)

      assert {:ok, linked} =
               Accounts.find_or_create_by_external_id("clerk_dotted_i", %{
                 email: "İNCI@test.com",
                 email_verified: true
               })

      assert linked.id == user.id
    end

    test "refuses a case-only email match bound to another Clerk id" do
      insert(:user, email: "Bound.Case@Test.com", external_id: "clerk_bound_case")

      assert {:error, :external_id_conflict} =
               Accounts.find_or_create_by_external_id("clerk_case_other", %{
                 email: "bound.case@test.com"
               })
    end

    test "creates new user when no external_id or email match" do
      assert {:ok, created} =
               Accounts.find_or_create_by_external_id("clerk_user_new", %{
                 email: "brand_new@test.com"
               })

      assert created.external_id == "clerk_user_new"
      assert created.email == "brand_new@test.com"
    end

    test "populates normalized_email via EmailNormalizer (gmail alias collapse)" do
      assert {:ok, created} =
               Accounts.find_or_create_by_external_id("clerk_alias", %{
                 email: "Me.Foo+spam@gmail.com"
               })

      assert created.email == "Me.Foo+spam@gmail.com"
      assert created.normalized_email == "mefoo@gmail.com"
    end

    test "populates normalized_email for non-aliasing domain (lowercase only)" do
      assert {:ok, created} =
               Accounts.find_or_create_by_external_id("clerk_business", %{
                 email: "User.Name@Acme.Co"
               })

      assert created.normalized_email == "user.name@acme.co"
    end

    test "returns existing user even if email changed in provider" do
      user = insert(:user, email: "old@test.com")

      user
      |> Ecto.Changeset.change(%{external_id: "clerk_stable"})
      |> Engram.Repo.update!(skip_tenant_check: true)

      # Provider reports a different email, but external_id is the same
      assert {:ok, found} =
               Accounts.find_or_create_by_external_id("clerk_stable", %{
                 email: "new@test.com"
               })

      assert found.id == user.id
      # external_id lookup takes precedence — email is NOT updated
      assert found.email == "old@test.com"
    end
  end

  describe "verify_password/2 — email case" do
    test "matches a lowercase-stored email regardless of input case" do
      {:ok, _} = Accounts.create_user_with_password("mixed@test.com", "longpassword1")
      assert {:ok, _} = Accounts.verify_password("  MiXeD@Test.COM ", "longpassword1")
    end

    test "matches a mixed-case-stored email (Clerk-synced rows keep provider case)" do
      user = insert(:user, email: "Upper.Case@Test.com")

      user
      |> Ecto.Changeset.change(%{password_hash: Bcrypt.hash_pwd_salt("longpassword1")})
      |> Engram.Repo.update!(skip_tenant_check: true)

      assert {:ok, found} = Accounts.verify_password("upper.case@test.com", "longpassword1")
      assert found.id == user.id
    end

    # Postgres lower() maps U+0130 to "i"; String.downcase gives "i" + U+0307.
    # Folding only the input in Elixir missed this stored row.
    test "matches a stored email whose letters Postgres folds differently" do
      user = insert(:user, email: "\u0130nfo@Test.com")

      user
      |> Ecto.Changeset.change(%{password_hash: Bcrypt.hash_pwd_salt("longpassword1")})
      |> Engram.Repo.update!(skip_tenant_check: true)

      assert {:ok, found} = Accounts.verify_password("\u0130nfo@Test.com", "longpassword1")
      assert found.id == user.id
    end

    # A password signup stores the Elixir fold (`Engram.Casefold`): U+0130
    # becomes "i" + U+0307, which Postgres lower() keeps, while lower() of the
    # typed address gives a plain "i". Comparing lower() alone missed it.
    test "matches a password signup whose address Postgres folds differently" do
      {:ok, user} = Accounts.create_user_with_password("\u0130nfo@Test.com", "longpassword1")

      assert {:ok, found} = Accounts.verify_password("\u0130nfo@Test.com", "longpassword1")
      assert found.id == user.id
    end

    # Both folds can name a row ("i" + U+0307 vs a plain "i"): the unique
    # index on lower(email) allows both, and the signup's own fold wins.
    test "prefers the signup fold when both folds name a user" do
      {:ok, signup} = Accounts.create_user_with_password("\u0130nfo@Test.com", "longpassword1")
      {:ok, _plain} = Accounts.create_user_with_password("info@test.com", "otherpassword1")

      assert {:ok, found} = Accounts.verify_password("\u0130nfo@Test.com", "longpassword1")
      assert found.id == signup.id
    end

    test "does not match a gmail dot/plus alias of the stored email" do
      {:ok, _} = Accounts.create_user_with_password("me.foo@gmail.com", "longpassword1")

      assert {:error, :invalid_credentials} =
               Accounts.verify_password("mefoo+x@gmail.com", "longpassword1")
    end
  end

  describe "create_user_with_password/2 — normalized_email" do
    test "populates normalized_email via EmailNormalizer" do
      assert {:ok, user} =
               Accounts.create_user_with_password("Me.Foo+x@gmail.com", "passw0rd!")

      assert user.email == "me.foo+x@gmail.com"
      assert user.normalized_email == "mefoo@gmail.com"
    end
  end

  describe "refresh tokens" do
    setup do
      user = insert(:user)
      %{user: user}
    end

    test "create and consume refresh token round-trip", %{user: user} do
      {:ok, raw_token, record} = Accounts.create_refresh_token(user)

      assert is_binary(raw_token)
      assert record.user_id == user.id
      refute is_nil(record.family_id)

      assert {:ok, same_user, new_raw, _new_record} = Accounts.consume_refresh_token(raw_token)
      assert same_user.id == user.id
      assert new_raw != raw_token
    end

    test "rejects completely invalid token" do
      assert {:error, :invalid_token} = Accounts.consume_refresh_token("bogus_token")
    end

    test "concurrent rotation within leeway issues a child without breach", %{user: user} do
      {:ok, raw_token, _record} = Accounts.create_refresh_token(user)

      # First rotation — succeeds normally.
      {:ok, _user, new_raw_1, _record_1} = Accounts.consume_refresh_token(raw_token)

      # A racing request that still holds the original (just-revoked) cookie
      # presents it again — this is a legitimate concurrent rotation race, NOT
      # a breach. It should succeed and yield a sibling child in the same
      # family, without invalidating any tokens.
      assert {:ok, same_user, new_raw_2, _record_2} = Accounts.consume_refresh_token(raw_token)
      assert same_user.id == user.id
      assert new_raw_2 != new_raw_1
      assert new_raw_2 != raw_token

      # Both rotated tokens still work — no family-wide revoke happened.
      assert {:ok, _, _, _} = Accounts.consume_refresh_token(new_raw_1)
      assert {:ok, _, _, _} = Accounts.consume_refresh_token(new_raw_2)
    end

    test "reuse of refresh token OUTSIDE the leeway window revokes the family",
         %{user: user} do
      import Ecto.Query

      {:ok, raw_token, _record} = Accounts.create_refresh_token(user)

      # Rotate once.
      {:ok, _user, new_raw, _new_record} = Accounts.consume_refresh_token(raw_token)

      # Age the revocation past the leeway window so a replay is genuinely
      # outside the legitimate-race grace period.
      stale = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      from(rt in Engram.Auth.RefreshToken, where: not is_nil(rt.revoked_at))
      |> Engram.Repo.update_all([set: [revoked_at: stale]], skip_tenant_check: true)

      # Now reuse counts as a breach: original 401s with :token_reused, and
      # every member of the family is stamped with the admin sentinel
      # timestamp (epoch 0) — outside the leeway window — so the legitimate
      # current child also 401s with :token_reused on next use. Rows stay
      # in place so `Connections.any_history?` can still see the lineage.
      assert {:error, :token_reused} = Accounts.consume_refresh_token(raw_token)
      assert {:error, :token_reused} = Accounts.consume_refresh_token(new_raw)
    end

    # #2231 guard: logout-everywhere (also account delete and password reset)
    # must not be undone by a refresh inside the rotation leeway.
    test "revoke_all_user_tokens: a refresh right after it is refused", %{user: user} do
      {:ok, raw_token, _record} = Accounts.create_refresh_token(user)
      {:ok, _user, current, _} = Accounts.consume_refresh_token(raw_token)

      Accounts.revoke_all_user_tokens(user)

      for raw <- [current, raw_token] do
        assert {:error, :token_reused} = Accounts.consume_refresh_token(raw)
      end
    end

    test "revoke_all_user_tokens force-disconnects live sockets", %{user: user} do
      {:ok, _raw, _record} = Accounts.create_refresh_token(user)
      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      Accounts.revoke_all_user_tokens(user)

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    end

    test "revoke_all_user_tokens kicks no socket when the caller rolls back",
         %{user: user} do
      {:ok, _raw, _record} = Accounts.create_refresh_token(user)
      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      assert {:error, :undone} =
               Engram.Repo.transaction_after_commit(fn ->
                 Accounts.revoke_all_user_tokens(user)
                 Engram.Repo.rollback(:undone)
               end)

      refute_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}, 100
    end

    test "revoke_token_family force-disconnects live sockets for affected users",
         %{user: user} do
      {:ok, _raw, record} = Accounts.create_refresh_token(user)
      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      Accounts.revoke_token_family(record.family_id)

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    end

    test "revoke_all_user_tokens preserves row history for Connections lookups",
         %{user: user} do
      import Ecto.Query

      {:ok, _raw, _record} = Accounts.create_refresh_token(user)

      Accounts.revoke_all_user_tokens(user)

      # Row count unchanged (rows stamped with sentinel, not deleted).
      count =
        Engram.Repo.aggregate(
          from(rt in Engram.Auth.RefreshToken, where: rt.user_id == ^user.id),
          :count,
          :id
        )

      assert count == 1
    end

    test "expired refresh token is rejected", %{user: user} do
      {:ok, raw_token, record} = Accounts.create_refresh_token(user)

      # Manually expire the token
      import Ecto.Query

      from(rt in Engram.Auth.RefreshToken, where: rt.id == ^record.id)
      |> Engram.Repo.update_all(
        [
          set: [
            expires_at:
              DateTime.add(DateTime.utc_now(), -1, :second) |> DateTime.truncate(:second)
          ]
        ],
        skip_tenant_check: true
      )

      assert {:error, :expired} = Accounts.consume_refresh_token(raw_token)
    end
  end

  describe "JWT" do
    test "generate and verify token round-trip" do
      user = insert(:user)

      token = Accounts.generate_jwt(user)
      assert {:ok, claims} = Accounts.verify_jwt(token)
      assert claims["user_id"] == user.id
    end

    test "rejects tampered token" do
      assert {:error, _reason} = Accounts.verify_jwt("garbage.token.here")
    end

    test "includes sub (external_id) and email so the active auth provider accepts the token" do
      # Regression: device flow mints access tokens via Accounts.generate_jwt/1.
      # If sub/email are missing, the Local provider rejects them with
      # :missing_claims and authenticated requests 401 in a refresh loop.
      user = insert(:user, external_id: "user-ext-abc", email: "alice@example.com")

      token = Accounts.generate_jwt(user)
      {:ok, claims} = Accounts.verify_jwt(token)

      assert claims["sub"] == "user-ext-abc"
      assert claims["email"] == "alice@example.com"
      assert claims["user_id"] == user.id
    end

    test "device-flow tokens are accepted by Local provider verify_token" do
      user = insert(:user, external_id: "user-ext-xyz", email: "bob@example.com")

      token = Accounts.generate_jwt(user)

      assert {:ok, %{external_id: "user-ext-xyz", email: "bob@example.com"}} =
               Engram.Auth.Providers.Local.verify_token(token)
    end
  end
end
