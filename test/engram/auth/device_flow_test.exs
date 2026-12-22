defmodule Engram.Auth.DeviceFlowTest do
  use Engram.DataCase, async: true

  import Ecto.Query

  alias Engram.Auth.{DeviceFlow, DeviceRefreshToken}
  alias Engram.Repo

  describe "start_device_flow/1" do
    test "creates a pending device authorization" do
      assert {:ok, auth} = DeviceFlow.start_device_flow("test_client_id")
      assert auth.status == "pending"
      assert auth.client_id == "test_client_id"
      assert byte_size(auth.device_code) == 64

      assert String.match?(
               auth.user_code,
               ~r/^[ABCDEFGHJKMNPQRSTUVWXYZ2345679]{4}-[ABCDEFGHJKMNPQRSTUVWXYZ2345679]{4}$/
             )

      assert DateTime.compare(auth.expires_at, DateTime.utc_now()) == :gt
    end

    test "generates unique device codes" do
      {:ok, auth1} = DeviceFlow.start_device_flow("client1")
      {:ok, auth2} = DeviceFlow.start_device_flow("client2")
      assert auth1.device_code != auth2.device_code
      assert auth1.user_code != auth2.user_code
    end

    test "stores optional vault_name hint" do
      assert {:ok, auth} = DeviceFlow.start_device_flow("client_1", "Local Vault")
      assert auth.vault_name == "Local Vault"
    end

    test "defaults vault_name to nil when omitted" do
      assert {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      assert auth.vault_name == nil
    end
  end

  describe "view_pending_code/2" do
    test "returns the hint stored at start time for a pending code" do
      reader = insert(:user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1", "Brainvault")
      assert DeviceFlow.view_pending_code(auth.user_code, reader.id) == {:ok, "Brainvault"}
    end

    # The distinction this whole function exists to preserve: a real code that
    # simply carried no vault-name hint is still a VALID code. Collapsing this
    # into the same nil as an unknown code is what let /link wave through any
    # 8-character typo.
    test "returns {:ok, nil} for a pending code with no hint — valid, just unnamed" do
      reader = insert(:user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      assert DeviceFlow.view_pending_code(auth.user_code, reader.id) == {:ok, nil}
    end

    test "returns :error for unknown code" do
      reader = insert(:user)
      assert DeviceFlow.view_pending_code("ZZZZ-ZZZZ", reader.id) == :error
    end

    test "returns :error once the code has been authorized (no longer pending)" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1", "Local")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      assert DeviceFlow.view_pending_code(auth.user_code, user.id) == :error
    end

    test "returns :error for expired code" do
      reader = insert(:user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1", "Local")
      past = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(da in Engram.Auth.DeviceAuthorization, where: da.id == ^auth.id),
        [set: [expires_at: past]],
        skip_tenant_check: true
      )

      assert DeviceFlow.view_pending_code(auth.user_code, reader.id) == :error
    end

    test "the first reader claims the code; subsequent reads by other users error" do
      first = insert(:user)
      second = insert(:user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1", "Sensitive Vault")

      # First user gets the name and atomically claims the row.
      assert DeviceFlow.view_pending_code(auth.user_code, first.id) == {:ok, "Sensitive Vault"}

      # Second user (e.g. someone who shoulder-surfed the code) is blocked.
      assert DeviceFlow.view_pending_code(auth.user_code, second.id) == :error

      # First user can re-read their own claim.
      assert DeviceFlow.view_pending_code(auth.user_code, first.id) == {:ok, "Sensitive Vault"}
    end
  end

  describe "device name hint" do
    test "is stored trimmed and shown only to the claiming viewer" do
      viewer = insert(:user)
      other = insert(:user)
      {:ok, auth} = DeviceFlow.start_device_flow("c", "Vault", "  todd-laptop ")
      assert auth.device_name == "todd-laptop"

      assert {:ok, %{vault_name: "Vault", device_name: "todd-laptop"}} =
               DeviceFlow.view_pending_hints(auth.user_code, viewer.id)

      assert DeviceFlow.view_pending_hints(auth.user_code, other.id) == :error
    end

    test "a blank, over-long or oversized name is dropped, never fails the link" do
      for bad <- ["   ", String.duplicate("a", 65), String.duplicate("a", 121)] do
        assert {:ok, auth} = DeviceFlow.start_device_flow("c", nil, bad)
        assert auth.device_name == nil
      end

      assert {:ok, ok} = DeviceFlow.start_device_flow("c", nil, String.duplicate("a", 64))
      assert ok.device_name == String.duplicate("a", 64)
    end
  end

  describe "authorize_device/3" do
    test "authorizes a pending device with user and vault" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      assert {:ok, updated} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      assert updated.status == "authorized"
      assert updated.user_id == user.id
      assert updated.vault_id == vault.id
    end

    test "rejects expired device code" do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      auth
      |> Ecto.Changeset.change(%{
        expires_at: DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      })
      |> Repo.update!()

      user = insert(:user)
      vault = insert(:vault, user: user)

      assert {:error, :not_found_or_expired} =
               DeviceFlow.authorize_device(auth.user_code, user, vault.id)
    end

    test "rejects already-authorized device code" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)

      assert {:error, :not_found_or_expired} =
               DeviceFlow.authorize_device(auth.user_code, user, vault.id)
    end

    test "rejects vault not owned by user" do
      user = insert(:user)
      other_user = insert(:user)
      vault = insert(:vault, user: other_user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      assert {:error, :vault_not_found} =
               DeviceFlow.authorize_device(auth.user_code, user, vault.id)
    end
  end

  describe "connection label" do
    defp link(user, vault, label) do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id, label)
      {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
      tokens
    end

    defp labels,
      do: Repo.all(from(rt in DeviceRefreshToken, select: rt.label), skip_tenant_check: true)

    test "carries the label onto the refresh token" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      link(user, vault, "Work laptop")
      assert labels() == ["Work laptop"]
    end

    test "trims the label; blank stores NULL" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      link(user, vault, "  Desk  ")
      link(user, vault, "   ")
      assert Enum.sort_by(labels(), &(&1 || "")) == [nil, "Desk"]
    end

    test "an over-long label is refused, not truncated" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      assert {:error, :invalid_label} =
               DeviceFlow.authorize_device(
                 auth.user_code,
                 user,
                 vault.id,
                 String.duplicate("a", 121)
               )
    end

    test "rotation keeps the label" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      tokens = link(user, vault, "Work laptop")
      {:ok, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)
      assert labels() == ["Work laptop", "Work laptop"]
    end
  end

  describe "exchange_device_code/1" do
    test "returns tokens for authorized device code" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)

      assert {:ok, result} = DeviceFlow.exchange_device_code(auth.device_code)
      assert is_binary(result.access_token)
      assert is_binary(result.refresh_token)
      assert String.starts_with?(result.refresh_token, "engram_rt_")
      assert result.vault_id == vault.id
      assert result.user_email == user.email
      assert result.expires_in == Engram.Token.ttl_seconds()
    end

    test "expires_in matches the actual JWT exp claim" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)

      {:ok, result} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, claims} = Engram.Token.verify_and_validate(result.access_token)

      # Compare values *inside* the JWT — `iat` is captured by the same call
      # that sets `exp`, so this is immune to scheduler delay between the
      # test capturing wall-clock time and the token actually being signed.
      jwt_ttl = claims["exp"] - claims["iat"]
      assert jwt_ttl == result.expires_in
    end

    test "marks device code as consumed after exchange" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, _} = DeviceFlow.exchange_device_code(auth.device_code)

      assert {:error, :expired_or_invalid} = DeviceFlow.exchange_device_code(auth.device_code)
    end

    test "returns authorization_pending for pending device code" do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      assert {:error, :authorization_pending} = DeviceFlow.exchange_device_code(auth.device_code)
    end

    test "returns expired_or_invalid for unknown device code" do
      assert {:error, :expired_or_invalid} = DeviceFlow.exchange_device_code("nonexistent")
    end
  end

  describe "device access tokens are marked as delegated" do
    # `RequireSession` keys on this claim to keep a plugin token off the
    # credential-management and admin planes. Both mint sites must set it.
    test "exchange and refresh both issue cred=device" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, refreshed} = DeviceFlow.refresh_access_token(initial.refresh_token)

      for token <- [initial.access_token, refreshed.access_token] do
        assert {:ok, %{"cred" => "device"}} = Engram.Token.verify_and_validate(token)
      end
    end
  end

  describe "refresh_access_token/1" do
    test "returns new token pair and rotates refresh token" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)

      assert {:ok, refreshed} = DeviceFlow.refresh_access_token(initial.refresh_token)
      assert is_binary(refreshed.access_token)
      assert is_binary(refreshed.refresh_token)
      assert refreshed.refresh_token != initial.refresh_token
      assert refreshed.expires_in == Engram.Token.ttl_seconds()
    end

    test "old refresh token still works within the grace window" do
      # Rotation is single-use, but a short grace window lets a client that lost
      # the rotated token (e.g. a plugin reload mid-refresh) recover instead of
      # being bricked for the token's full 90-day life.
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, _} = DeviceFlow.refresh_access_token(initial.refresh_token)

      # Immediate reuse (well within the grace window) still succeeds.
      assert {:ok, refreshed} = DeviceFlow.refresh_access_token(initial.refresh_token)
      assert is_binary(refreshed.access_token)
    end

    test "old refresh token is rejected after the grace window expires" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, _} = DeviceFlow.refresh_access_token(initial.refresh_token)

      # Age the revocation past the grace window.
      stale = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        [set: [revoked_at: stale]],
        skip_tenant_check: true
      )

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(initial.refresh_token)
    end

    test "rejects unknown refresh token" do
      assert {:error, :invalid_refresh_token} = DeviceFlow.refresh_access_token("engram_rt_fake")
    end

    test "rotation keeps the new token in the same family" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, _} = DeviceFlow.refresh_access_token(initial.refresh_token)

      families =
        Repo.all(from(rt in DeviceRefreshToken, select: rt.family_id), skip_tenant_check: true)

      assert length(families) == 2
      assert length(Enum.uniq(families)) == 1
    end

    test "a fresh login starts a distinct family" do
      user = insert(:user)
      vault = insert(:vault, user: user)

      {:ok, a} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(a.user_code, user, vault.id)
      {:ok, _} = DeviceFlow.exchange_device_code(a.device_code)

      {:ok, b} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(b.user_code, user, vault.id)
      {:ok, _} = DeviceFlow.exchange_device_code(b.device_code)

      families =
        Repo.all(from(rt in DeviceRefreshToken, select: rt.family_id), skip_tenant_check: true)

      assert length(Enum.uniq(families)) == 2
    end

    test "reuse outside the leeway revokes the entire token family" do
      # The security-defining case (RFC 9700 §4.14.2): replaying a rotated token
      # after the leeway is treated as a breach. The whole family is invalidated,
      # so even the *current, still-valid* token is rejected and the user must
      # re-authenticate.
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)

      # initial -> current, both in the same family.
      {:ok, current} = DeviceFlow.refresh_access_token(initial.refresh_token)

      # Age the old token's revocation past the leeway so its replay is a breach.
      stale = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        [set: [revoked_at: stale]],
        skip_tenant_check: true
      )

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(initial.refresh_token)

      # Family nuked: the current valid token no longer works.
      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(current.refresh_token)
    end

    test "a breach only revokes the offending family, not other families" do
      user = insert(:user)
      vault = insert(:vault, user: user)

      # Family A: rotate then breach.
      {:ok, a} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(a.user_code, user, vault.id)
      {:ok, a0} = DeviceFlow.exchange_device_code(a.device_code)
      {:ok, _a1} = DeviceFlow.refresh_access_token(a0.refresh_token)

      # Family B: independent, healthy login.
      {:ok, b} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(b.user_code, user, vault.id)
      {:ok, b0} = DeviceFlow.exchange_device_code(b.device_code)

      stale = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        [set: [revoked_at: stale]],
        skip_tenant_check: true
      )

      # Breach family A.
      assert {:error, :invalid_refresh_token} = DeviceFlow.refresh_access_token(a0.refresh_token)

      # Family B is untouched.
      assert {:ok, _} = DeviceFlow.refresh_access_token(b0.refresh_token)
    end

    test "an expired token is rejected and never triggers family revocation" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, current} = DeviceFlow.refresh_access_token(initial.refresh_token)

      # Expire the whole family.
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken),
        [set: [expires_at: past]],
        skip_tenant_check: true
      )

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(current.refresh_token)
    end
  end

  describe "refresh_access_token/1 grace window" do
    # The plugin window stays 30s (`Engram.Auth.RefreshLeeway`) while MCP OAuth
    # uses 60s: within the window device flow mints a child without MCP's
    # successor-unused check or re-issue cap, so widening it widens an
    # undetected fork (adversarial review of #2209). These pin the 30s edges.
    defp rotated_family do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, current} = DeviceFlow.refresh_access_token(initial.refresh_token)
      {initial, current}
    end

    defp age_revocations(seconds) do
      at = DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.truncate(:second)

      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        [set: [revoked_at: at]],
        skip_tenant_check: true
      )
    end

    test "a replay just inside the window (29s) is a benign retry" do
      {initial, current} = rotated_family()
      age_revocations(29)

      assert {:ok, _} = DeviceFlow.refresh_access_token(initial.refresh_token)
      assert {:ok, _} = DeviceFlow.refresh_access_token(current.refresh_token)
    end

    test "a replay 31s after rotation revokes the family (not MCP's 60s)" do
      {initial, current} = rotated_family()
      age_revocations(31)

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(initial.refresh_token)

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(current.refresh_token)
    end

    test "reuse detection logs how long ago the token was revoked" do
      {initial, _current} = rotated_family()
      age_revocations(600)

      log =
        ExUnit.CaptureLog.capture_log([metadata: [:seconds_since_revoked]], fn ->
          DeviceFlow.refresh_access_token(initial.refresh_token)
        end)

      assert log =~ "device refresh-token reuse detected"
      assert log =~ ~r/seconds_since_revoked=(599|600|601)/
    end
  end

  # #2231: Disconnect and vault delete stamp `revoked_at = now`, which lands
  # inside `RefreshLeeway`. Unless the leeway also requires a live family, the
  # disconnected plugin's next refresh is read as a benign rotation retry and
  # mints a fresh live token: the device comes back connected.
  describe "a revoked device stays revoked inside the leeway (#2231)" do
    defp linked_device do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, initial} = DeviceFlow.exchange_device_code(auth.device_code)
      {:ok, current} = DeviceFlow.refresh_access_token(initial.refresh_token)
      family_id = Repo.one!(from(rt in DeviceRefreshToken, select: rt.family_id, limit: 1))
      %{user: user, vault: vault, family_id: family_id, initial: initial, current: current}
    end

    defp live_tokens(family_id) do
      Repo.aggregate(
        from(rt in DeviceRefreshToken,
          where: rt.family_id == ^family_id and is_nil(rt.revoked_at)
        ),
        :count
      )
    end

    test "Disconnect: the current token is refused at once and mints nothing" do
      d = linked_device()
      :ok = Engram.Connections.revoke_device_family(d.user.id, d.family_id)

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(d.current.refresh_token)

      assert live_tokens(d.family_id) == 0
      # The rows survive (Disconnect stays idempotent, the swap cooldown still
      # sees the revoke): refusing a dead family deletes nothing.
      assert :ok = Engram.Connections.revoke_device_family(d.user.id, d.family_id)
      assert %DateTime{} = Engram.Connections.most_recent_device_revoke(d.user.id)
    end

    test "Disconnect: the just-rotated predecessor cannot resurrect the family" do
      d = linked_device()
      :ok = Engram.Connections.revoke_device_family(d.user.id, d.family_id)

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(d.initial.refresh_token)

      assert live_tokens(d.family_id) == 0
    end

    test "vault delete: the device's token is refused at once and mints nothing" do
      d = linked_device()
      :ok = Engram.Connections.revoke_by_vault(d.user.id, d.vault.id)

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(d.current.refresh_token)

      assert live_tokens(d.family_id) == 0
    end

    # The swap cooldown is for a device the user took away. Rotation also
    # stamps `revoked_at`, and must not read as one, or a Free user with one
    # active plugin can never link a second device.
    test "an actively rotating device starts no swap cooldown" do
      d = linked_device()
      {:ok, _} = DeviceFlow.refresh_access_token(d.current.refresh_token)

      assert Engram.Connections.most_recent_device_revoke(d.user.id) == nil
    end

    # logout-everywhere, password reset and account delete all route through
    # `Accounts.revoke_all_user_tokens/1`; a plugin must not outlive them.
    test "logout-everywhere revokes the device too" do
      d = linked_device()
      Engram.Accounts.revoke_all_user_tokens(d.user)

      for raw <- [d.current.refresh_token, d.initial.refresh_token] do
        assert {:error, :invalid_refresh_token} = DeviceFlow.refresh_access_token(raw)
      end

      assert live_tokens(d.family_id) == 0
      # Not a Disconnect: it must not start the Free plan's device-swap cooldown.
      assert Engram.Connections.most_recent_device_revoke(d.user.id) == nil
    end

    for field <- [:deleted_at, :suspended_at] do
      test "a #{field} user's device cannot refresh" do
        d = linked_device()

        d.user
        |> Ecto.Changeset.change(%{unquote(field) => DateTime.utc_now()})
        |> Repo.update!(skip_tenant_check: true)

        assert {:error, :invalid_refresh_token} =
                 DeviceFlow.refresh_access_token(d.current.refresh_token)

        assert live_tokens(d.family_id) == 1
      end
    end

    # The leeway's reason to exist must survive the fix: a plugin that lost the
    # rotation response (or raced itself) retries the old token and recovers.
    test "a rotation retry inside the leeway still succeeds, repeatedly" do
      d = linked_device()

      assert {:ok, r1} = DeviceFlow.refresh_access_token(d.initial.refresh_token)
      assert {:ok, r2} = DeviceFlow.refresh_access_token(d.initial.refresh_token)
      assert {:ok, _} = DeviceFlow.refresh_access_token(r1.refresh_token)
      assert {:ok, _} = DeviceFlow.refresh_access_token(r2.refresh_token)
      assert {:ok, _} = DeviceFlow.refresh_access_token(d.current.refresh_token)
    end
  end

  # #3236: the reply to a rotation is lost, so the plugin holds only the
  # replaced token. It picked the next token itself and saved it first, so it
  # sends the same pair again and the server recognises its own rotation.
  describe "refresh_access_token/2, client-chosen next token (#3236)" do
    defp next_token, do: Engram.Crypto.OneTimeToken.raw(prefix: "engram_rt_")

    defp fresh_device do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)
      {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
      row = row(tokens.refresh_token)
      %{user: user, vault: vault, family_id: row.family_id, old: tokens.refresh_token}
    end

    defp row(raw) do
      Repo.get_by(DeviceRefreshToken, [token_hash: Engram.Crypto.sha256_hex(raw)],
        skip_tenant_check: true
      )
    end

    # Every column of every row: "changed nothing" means equal before and after.
    defp all_rows do
      from(rt in DeviceRefreshToken, order_by: rt.id)
      |> Repo.all(skip_tenant_check: true)
      |> Enum.map(&Map.take(&1, DeviceRefreshToken.__schema__(:fields)))
    end

    defp age_family(family_id, seconds) do
      stale = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)

      from(rt in DeviceRefreshToken,
        where: rt.family_id == ^family_id and not is_nil(rt.revoked_at)
      )
      |> Repo.update_all([set: [revoked_at: stale]], skip_tenant_check: true)
    end

    defp refute_changes(fun) do
      before = all_rows()
      assert {:error, :invalid_refresh_token} = fun.()
      assert all_rows() == before
    end

    test "a live token rotates into the token the client chose" do
      d = fresh_device()
      next = next_token()

      assert {:ok, %{refresh_token: ^next} = reply} = DeviceFlow.refresh_access_token(d.old, next)
      assert is_binary(reply.access_token)
      assert reply.expires_in == Engram.Token.ttl_seconds()
      assert %{revoked_at: nil, family_id: family_id, label: label} = row(next)
      assert family_id == d.family_id
      assert label == row(d.old).label
      assert %DateTime{} = row(d.old).revoked_at
      assert {:ok, _} = DeviceFlow.refresh_access_token(next)
    end

    malformed = [
      {"nil", nil},
      {"empty", ""},
      {"no prefix", String.duplicate("A", 43)},
      {"another prefix", "engram_xx_" <> String.duplicate("A", 43)},
      {"too short", "engram_rt_" <> String.duplicate("A", 42)},
      {"too long", "engram_rt_" <> String.duplicate("A", 44)},
      {"padded", "engram_rt_" <> String.duplicate("A", 43) <> "="},
      {"standard alphabet", "engram_rt_" <> String.duplicate("A", 42) <> "+"},
      {"an integer", 7},
      {"a map", Macro.escape(%{"a" => "b"})},
      {"a list", ["engram_rt_" <> String.duplicate("A", 43)]}
    ]

    for {name, value} <- malformed do
      test "a malformed next (#{name}) is ignored: the server mints its own" do
        d = fresh_device()
        next = unquote(value)

        assert {:ok, reply} = DeviceFlow.refresh_access_token(d.old, next)
        assert reply.refresh_token != next
        assert String.starts_with?(reply.refresh_token, "engram_rt_")
        assert {:ok, _} = DeviceFlow.refresh_access_token(reply.refresh_token)
      end
    end

    for {name, seconds} <- [{"at once", 0}, {"after 31 s", 31}, {"after 6 days", 6 * 86_400}] do
      test "the same pair again #{name}: same next, no row written, no breach" do
        d = fresh_device()
        next = next_token()
        {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
        age_family(d.family_id, unquote(seconds))
        before = all_rows()

        log =
          ExUnit.CaptureLog.capture_log([level: :warning], fn ->
            for _ <- 1..2 do
              assert {:ok, %{refresh_token: ^next, access_token: access}} =
                       DeviceFlow.refresh_access_token(d.old, next)

              assert {:ok, claims} = Engram.Accounts.verify_jwt(access)
              assert claims["dfid"] == d.family_id
              assert claims["user_id"] == d.user.id
            end
          end)

        refute log =~ "reuse detected"
        assert all_rows() == before
        assert {:ok, _} = DeviceFlow.refresh_access_token(next)
      end
    end

    test "the pair still answers after cleanup deleted the old row, by rotating next" do
      d = fresh_device()
      next = next_token()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      age_family(d.family_id, 8 * 86_400)
      DeviceFlow.cleanup_expired()
      assert row(d.old) == nil

      assert {:ok, reply} = DeviceFlow.refresh_access_token(d.old, next)
      assert reply.refresh_token != next
      assert %{revoked_at: nil, family_id: family_id} = row(reply.refresh_token)
      assert family_id == d.family_id
      assert %DateTime{} = row(next).revoked_at
      # Neither half alone gains anything from the other being unknown.
      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(d.old, next_token())
    end

    # A thief holding only the live token must not get access tokens without a
    # rotation: the rotation is what exposes them when the real device returns.
    test "a stolen live token behind a made-up old one rotates, so its reuse is detected" do
      d = fresh_device()

      assert {:ok, thief} = DeviceFlow.refresh_access_token(next_token(), d.old)
      assert thief.refresh_token != d.old
      assert %DateTime{} = row(d.old).revoked_at
      age_family(d.family_id, 31)

      # The real device comes back with its own next token: breach.
      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(d.old, next_token())

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(thief.refresh_token)

      assert all_rows() == []
    end

    test "a replaced token behind a made-up old one past the window is a breach" do
      d = fresh_device()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next_token())
      age_family(d.family_id, 31)

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(next_token(), d.old)

      assert all_rows() == []
    end

    test "the old token alone after 31 s still ends the sign-in" do
      d = fresh_device()
      next = next_token()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      age_family(d.family_id, 31)

      assert {:error, :invalid_refresh_token} = DeviceFlow.refresh_access_token(d.old)
      assert all_rows() == []
      assert {:error, :invalid_refresh_token} = DeviceFlow.refresh_access_token(d.old, next)
    end

    test "a replaced token with an unknown next: a child inside the window, stored under next" do
      d = fresh_device()
      {:ok, first} = DeviceFlow.refresh_access_token(d.old)
      next = next_token()

      assert {:ok, %{refresh_token: ^next}} = DeviceFlow.refresh_access_token(d.old, next)
      assert row(next).family_id == d.family_id
      assert row(first.refresh_token).revoked_at == nil
    end

    test "a replaced token with an unknown next past the window is a breach" do
      d = fresh_device()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old)
      age_family(d.family_id, 31)

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(d.old, next_token())

      assert all_rows() == []
    end

    test "both tokens replaced: a breach past the window" do
      d = fresh_device()
      next = next_token()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      {:ok, _} = DeviceFlow.refresh_access_token(next)
      age_family(d.family_id, 31)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :invalid_refresh_token} = DeviceFlow.refresh_access_token(d.old, next)
        end)

      assert log =~ "device refresh-token reuse detected"
      assert all_rows() == []
    end

    test "both tokens replaced inside the window: a server-minted child, as the old one alone" do
      d = fresh_device()
      next = next_token()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      {:ok, _} = DeviceFlow.refresh_access_token(next)

      assert {:ok, reply} = DeviceFlow.refresh_access_token(d.old, next)
      assert reply.refresh_token not in [d.old, next]
    end

    test "next equal to old is refused and changes nothing" do
      d = fresh_device()
      refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, d.old) end)
      assert {:ok, current} = DeviceFlow.refresh_access_token(d.old)

      # Also once `old` was replaced, where `old` alone would be a breach.
      age_family(d.family_id, 31)
      refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, d.old) end)
      assert {:ok, _} = DeviceFlow.refresh_access_token(current.refresh_token)
    end

    for state <- [:live, :replaced] do
      test "a next owned by another user is refused and kills nothing (old #{state})" do
        d = fresh_device()
        other = fresh_device()
        if unquote(state) == :replaced, do: DeviceFlow.refresh_access_token(d.old, next_token())
        age_family(d.family_id, 31)

        refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, other.old) end)
      end

      test "a next from another sign-in of the same user is refused (old #{state})" do
        d = fresh_device()
        {:ok, auth} = DeviceFlow.start_device_flow("client_1")
        {:ok, _} = DeviceFlow.authorize_device(auth.user_code, d.user, d.vault.id)
        {:ok, other} = DeviceFlow.exchange_device_code(auth.device_code)
        if unquote(state) == :replaced, do: DeviceFlow.refresh_access_token(d.old, next_token())
        age_family(d.family_id, 31)

        refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, other.refresh_token) end)
      end
    end

    # No client gets here: the pair is always (replaced, live) or (x, unknown).
    test "a live old with a next already in its family is refused and changes nothing" do
      d = fresh_device()
      {:ok, a} = DeviceFlow.refresh_access_token(d.old)
      {:ok, b} = DeviceFlow.refresh_access_token(d.old)

      refute_changes(fn -> DeviceFlow.refresh_access_token(a.refresh_token, b.refresh_token) end)
      refute_changes(fn -> DeviceFlow.refresh_access_token(a.refresh_token, d.old) end)
    end

    test "an expired next is refused and changes nothing" do
      d = fresh_device()
      next = next_token()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

      row(next)
      |> Ecto.Changeset.change(expires_at: past)
      |> Repo.update!(skip_tenant_check: true)

      refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, next) end)
    end

    test "Disconnect between the two sends: the repeat is refused" do
      d = fresh_device()
      next = next_token()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      :ok = Engram.Connections.revoke_device_family(d.user.id, d.family_id)

      refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, next) end)
    end

    test "Disconnect before the first send arrives: refused, nothing minted" do
      d = fresh_device()
      :ok = Engram.Connections.revoke_device_family(d.user.id, d.family_id)
      refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, next_token()) end)
    end

    for field <- [:deleted_at, :suspended_at] do
      test "a #{field} user's repeat is refused and changes nothing" do
        d = fresh_device()
        next = next_token()
        {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)

        d.user
        |> Ecto.Changeset.change(%{unquote(field) => DateTime.utc_now()})
        |> Repo.update!(skip_tenant_check: true)

        refute_changes(fn -> DeviceFlow.refresh_access_token(d.old, next) end)
      end
    end

    test "a repeat is counted, tagged by whether the window alone would have saved it" do
      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :auth, :device_refresh_repeat]])

      d = fresh_device()
      next = next_token()
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      refute_received {_, ^ref, _, _}

      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      assert_received {_, ^ref, %{count: 1}, %{leeway: :inside}}

      age_family(d.family_id, 31)
      {:ok, _} = DeviceFlow.refresh_access_token(d.old, next)
      assert_received {_, ^ref, %{count: 1}, %{leeway: :past}}
    end
  end

  describe "plugin_connected onboarding hook" do
    test "records plugin_connected on successful exchange" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      {:ok, auth} = DeviceFlow.start_device_flow("plugin")
      {:ok, _} = DeviceFlow.authorize_device(auth.user_code, user, vault.id)

      {:ok, _tokens} = DeviceFlow.exchange_device_code(auth.device_code)

      assert "plugin_connected" in Engram.Onboarding.list_actions(user.id)
    end
  end

  describe "cleanup_expired/0" do
    test "deletes expired device authorizations" do
      {:ok, auth} = DeviceFlow.start_device_flow("client_1")

      auth
      |> Ecto.Changeset.change(%{
        expires_at:
          DateTime.utc_now() |> DateTime.add(-7200, :second) |> DateTime.truncate(:second)
      })
      |> Repo.update!()

      {deleted, _} = DeviceFlow.cleanup_expired()
      assert deleted >= 1
    end

    # A refresh token that expired without ever being rotated (an abandoned
    # device) was never deleted: only revoked rows were. Expired tokens are
    # refused before revocation is looked at, so deleting them changes no
    # outcome. The current head of a live device is kept.
    test "deletes refresh tokens expired over a week ago, never revoked or not" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      long_ago = DateTime.utc_now(:second) |> DateTime.add(-8 * 24 * 3600, :second)
      recent = DateTime.utc_now(:second) |> DateTime.add(-3600, :second)

      abandoned = insert(:device_refresh_token, user: user, vault: vault, expires_at: long_ago)
      just_expired = insert(:device_refresh_token, user: user, vault: vault, expires_at: recent)
      live = insert(:device_refresh_token, user: user, vault: vault)

      old_revoked =
        insert(:device_refresh_token, user: user, vault: vault, revoked_at: long_ago)

      new_revoked = insert(:device_refresh_token, user: user, vault: vault, revoked_at: recent)

      DeviceFlow.cleanup_expired()

      left =
        from(t in DeviceRefreshToken, where: t.user_id == ^user.id, select: t.id)
        |> Repo.all(skip_tenant_check: true)
        |> MapSet.new()

      refute abandoned.id in left
      refute old_revoked.id in left
      assert just_expired.id in left
      assert live.id in left
      assert new_revoked.id in left
    end
  end

  describe "authorize_device/3 vault ownership" do
    # The ownership lookup must reject soft-deleted vaults — OAuth's
    # verify_vault_ownership/2 already filters deleted_at; the device flow
    # used the same query without the filter and could bind a device to a
    # vault the user had deleted.
    test "rejects a soft-deleted vault" do
      user = insert(:user)
      vault = insert(:vault, user: user, deleted_at: DateTime.utc_now(:second))
      {:ok, auth} = DeviceFlow.start_device_flow("client_softdel")

      assert {:error, :vault_not_found} =
               DeviceFlow.authorize_device(auth.user_code, user, vault.id)
    end
  end
end
