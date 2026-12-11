defmodule EngramWeb.DeviceRevocationTest do
  @moduledoc """
  Disconnecting a plugin device must end its access tokens and its open
  socket at once, the way an API-key or OAuth revoke does, not when the
  15-minute access token expires.

  A device access token names its refresh-token family (`dfid`), and
  `Engram.Accounts.grant_claims/1`, the read every authenticated HTTP request,
  socket connect and channel join goes through, refuses one whose family is
  dead. Every revoke path also disconnects the owner's sockets.

  A token minted before `dfid` existed carries no family, so nothing can name
  it: it stays valid until its own `exp` and picks the claim up at its next
  refresh. That is the migration path, and it logs nobody out.
  """
  use EngramWeb.ChannelCase, async: false

  import Ecto.Query

  alias Engram.{Accounts, Connections, Repo}
  alias Engram.Auth.{DeviceFlow, DeviceRefreshToken}

  setup do
    # A token's `sub` is the user's external_id (`Accounts.generate_jwt/2`).
    user = :user |> insert() |> EngramWeb.ConnCase.ensure_external_id()
    vault = insert(:vault, user: user)
    topic = "user_socket:#{user.id}"
    EngramWeb.Endpoint.subscribe(topic)
    %{user: user, vault: vault, topic: topic}
  end

  defp link(ctx) do
    {:ok, auth} = DeviceFlow.start_device_flow("client_#{System.unique_integer([:positive])}")
    {:ok, _} = DeviceFlow.authorize_device(auth.user_code, ctx.user, ctx.vault.id)
    {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
    {:ok, claims} = Engram.Token.verify(tokens.access_token)
    Map.put(tokens, :family_id, claims["dfid"])
  end

  defp drain_disconnects(topic) do
    receive do
      %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"} -> drain_disconnects(topic)
    after
      0 -> :ok
    end
  end

  describe "device access tokens name their family" do
    test "exchange and refresh both carry the family id", ctx do
      tokens = link(ctx)
      assert is_binary(tokens.family_id)

      family = Repo.one!(from(rt in DeviceRefreshToken, select: rt.family_id, limit: 1))
      assert tokens.family_id == family

      {:ok, child} = DeviceFlow.refresh_access_token(tokens.refresh_token)
      assert {:ok, %{"dfid" => ^family}} = Engram.Token.verify(child.access_token)
    end

    test "a live device token reads as live", ctx do
      tokens = link(ctx)
      assert {:ok, %{"cred" => "device"}} = Accounts.grant_claims(tokens.access_token)
    end
  end

  describe "Disconnect kills the device's access tokens and socket" do
    test "the current access token is refused at once", ctx do
      tokens = link(ctx)
      # Warm the cache: the refusal must not depend on a cold read.
      assert {:ok, _} = Accounts.grant_claims(tokens.access_token)

      :ok = Connections.revoke_device_family(ctx.user.id, tokens.family_id)

      assert Accounts.grant_claims(tokens.access_token) == :revoked
    end

    test "an access token minted by an earlier rotation is refused too", ctx do
      tokens = link(ctx)
      {:ok, child} = DeviceFlow.refresh_access_token(tokens.refresh_token)
      assert {:ok, _} = Accounts.grant_claims(tokens.access_token)

      :ok = Connections.revoke_device_family(ctx.user.id, tokens.family_id)

      for token <- [tokens.access_token, child.access_token],
          do: assert(Accounts.grant_claims(token) == :revoked)
    end

    test "disconnects the owner's sockets", ctx do
      tokens = link(ctx)
      drain_disconnects(ctx.topic)
      topic = ctx.topic

      :ok = Connections.revoke_device_family(ctx.user.id, tokens.family_id)

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    end

    test "an unknown family disconnects nobody", ctx do
      drain_disconnects(ctx.topic)
      topic = ctx.topic

      assert {:error, :not_found} =
               Connections.revoke_device_family(ctx.user.id, Ecto.UUID.generate())

      refute_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}, 50
    end

    test "the socket cannot reconnect with the revoked token", ctx do
      tokens = link(ctx)
      assert {:ok, _} = connect(EngramWeb.UserSocket, %{"token" => tokens.access_token})

      :ok = Connections.revoke_device_family(ctx.user.id, tokens.family_id)

      assert :error = connect(EngramWeb.UserSocket, %{"token" => tokens.access_token})
    end

    test "another device of the same user keeps working", ctx do
      kept = link(ctx)
      gone = link(ctx)
      assert kept.family_id != gone.family_id

      :ok = Connections.revoke_device_family(ctx.user.id, gone.family_id)

      assert {:ok, _} = Accounts.grant_claims(kept.access_token)
      assert Accounts.grant_claims(gone.access_token) == :revoked
    end
  end

  describe "other revoke paths kill the access token too" do
    test "vault delete", ctx do
      tokens = link(ctx)
      assert {:ok, _} = Accounts.grant_claims(tokens.access_token)

      :ok = Connections.revoke_by_vault(ctx.user.id, ctx.vault.id)

      assert Accounts.grant_claims(tokens.access_token) == :revoked
    end

    test "logout everywhere", ctx do
      tokens = link(ctx)
      assert {:ok, _} = Accounts.grant_claims(tokens.access_token)

      Accounts.revoke_all_user_tokens(ctx.user)

      assert Accounts.grant_claims(tokens.access_token) == :revoked
    end

    test "refresh-token reuse (breach) kills the family's access tokens", ctx do
      tokens = link(ctx)
      {:ok, _child} = DeviceFlow.refresh_access_token(tokens.refresh_token)
      assert {:ok, _} = Accounts.grant_claims(tokens.access_token)

      # Push the rotation outside the leeway, then replay the rotated token.
      Repo.update_all(
        from(rt in DeviceRefreshToken, where: not is_nil(rt.revoked_at)),
        set: [revoked_at: DateTime.add(DateTime.utc_now(:second), -3600, :second)]
      )

      assert {:error, :invalid_refresh_token} =
               DeviceFlow.refresh_access_token(tokens.refresh_token)

      assert Accounts.grant_claims(tokens.access_token) == :revoked
    end
  end

  describe "edge cases" do
    test "a family id naming another user's family is refused", ctx do
      other = insert(:user)
      other_vault = insert(:vault, user: other)
      theirs = link(%{ctx | user: other, vault: other_vault})

      forged =
        Accounts.generate_jwt(ctx.user, %{"cred" => "device", "dfid" => theirs.family_id})

      assert Accounts.grant_claims(forged) == :revoked
    end

    test "a malformed family id is refused", ctx do
      forged = Accounts.generate_jwt(ctx.user, %{"cred" => "device", "dfid" => "not-a-uuid"})
      assert Accounts.grant_claims(forged) == :revoked
    end

    # Migration: a token minted before `dfid` names no family. It keeps
    # working until its `exp` (15 minutes), and its refresh mints a named one.
    test "a pre-existing token without a family id keeps working", ctx do
      legacy = Accounts.generate_jwt(ctx.user, %{"cred" => "device"})
      assert {:ok, %{"cred" => "device"}} = Accounts.grant_claims(legacy)
    end
  end
end
