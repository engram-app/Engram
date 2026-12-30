defmodule Engram.SecurityEventsTest do
  @moduledoc """
  #855: what got or lost access to an account is recorded once per change, at
  the place that makes the change, and never decides whether it happens.
  """
  # async: false: alters `security_events` and drops the database role.
  use Engram.DataCase, async: false

  import Engram.OAuthHelpers, only: [code_from_redirect: 1, pkce_pair: 0]
  import Engram.RlsCase
  import ExUnit.CaptureLog

  alias Engram.Accounts
  alias Engram.Accounts.Lifecycle
  alias Engram.Auth.{DeviceFlow, DeviceRefreshToken}
  alias Engram.Connections
  alias Engram.OAuth
  alias Engram.OAuth.AuthorizationCode
  alias Engram.SecurityEvents
  alias Engram.SecurityEvents.Event
  alias Engram.Vaults.Vault
  alias Engram.Workers.AnalyticsEventsPrune
  alias Engram.Workers.CleanupVault

  @redirect "https://claude.ai/api/mcp/auth_callback"

  setup do
    user = insert(:user)
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp link(ctx, label) do
    {:ok, auth} = DeviceFlow.start_device_flow("client_1")
    {:ok, _} = DeviceFlow.authorize_device(auth.user_code, ctx.user, ctx.vault.id, label)
    {:ok, tokens} = DeviceFlow.exchange_device_code(auth.device_code)
    tokens
  end

  defp device_family(user) do
    Repo.one!(
      from(t in DeviceRefreshToken,
        where: t.user_id == ^user.id,
        distinct: true,
        select: t.family_id
      )
    )
  end

  defp connect(user, client_name) do
    {:ok, client} =
      OAuth.register_client(%{"redirect_uris" => [@redirect], "client_name" => client_name})

    {verifier, challenge} = pkce_pair()

    {:ok, validated} =
      OAuth.validate_authorization_request(%{
        "client_id" => client.client_id,
        "redirect_uri" => @redirect,
        "response_type" => "code",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "state" => "xyz",
        "scope" => "mcp"
      })

    {:ok, url} = OAuth.mint_authorization_code(user, validated, :all, nil)

    params = %{
      "grant_type" => "authorization_code",
      "code" => code_from_redirect(url),
      "redirect_uri" => @redirect,
      "client_id" => client.client_id,
      "code_verifier" => verifier
    }

    {client, params, OAuth.exchange_authorization_code(params)}
  end

  # Everything stored for the user, oldest first.
  defp stored(user) do
    Repo.all(from(e in Event, where: e.user_id == ^user.id, order_by: e.id),
      skip_tenant_check: true
    )
  end

  defp events(user), do: Enum.map(stored(user), &{&1.kind, &1.metadata})

  describe "each access change is recorded once" do
    test "an app connected, then disconnected", ctx do
      assert {client, _, {:ok, _}} = connect(ctx.user, "Claude")
      assert events(ctx.user) == [{"app_connected", %{"name" => "Claude"}}]

      assert :ok = Connections.revoke_oauth_family(ctx.user.id, client.client_id, nil)

      assert [_, {"connection_revoked", %{"name" => "Claude", "type" => "app"}}] =
               events(ctx.user)

      # Revoking what is already gone changes nothing.
      Connections.revoke_oauth_family(ctx.user.id, client.client_id, nil)
      assert length(events(ctx.user)) == 2
    end

    test "an app ended by a replayed code", ctx do
      assert {_, params, {:ok, _}} = connect(ctx.user, "Claude")

      # Past the window in which a second try counts as a retry.
      Repo.update_all(
        from(c in AuthorizationCode, where: c.user_id == ^ctx.user.id),
        [
          set: [
            consumed_at: DateTime.add(DateTime.utc_now(:second), -3600),
            expires_at: DateTime.add(DateTime.utc_now(:second), 600)
          ]
        ],
        skip_tenant_check: true
      )

      assert {:error, _} = OAuth.exchange_authorization_code(params)

      assert ["app_connected", "connection_revoked"] = Enum.map(stored(ctx.user), & &1.kind)
    end

    test "refreshing an app's token records nothing", ctx do
      assert {client, _, {:ok, tokens}} = connect(ctx.user, "Claude")

      assert {:ok, _} =
               OAuth.rotate_refresh_token(tokens.refresh_token, client.client_id)

      assert [{"app_connected", _}] = events(ctx.user)
    end

    test "a device linked, refreshed, then disconnected", ctx do
      tokens = link(ctx, "Laptop")
      assert {:ok, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)
      assert events(ctx.user) == [{"device_linked", %{"name" => "Laptop"}}]

      family = device_family(ctx.user)
      assert :ok = Connections.revoke_device_family(ctx.user.id, family)
      assert :ok = Connections.revoke_device_family(ctx.user.id, family)

      assert [_, {"connection_revoked", %{"name" => "Laptop", "type" => "device"}}] =
               events(ctx.user)
    end

    test "an unnamed app or device goes by the name the connections list shows", ctx do
      link(ctx, nil)
      # Not what the client calls itself: the list shows the known app's name.
      assert {_, _, {:ok, _}} = connect(ctx.user, "claude-web-client")

      connections = Connections.list_for_user(ctx.user)
      listed = Enum.map(connections, & &1.name)
      assert "claude-web-client" not in listed
      assert Enum.sort(for {_, m} <- events(ctx.user), do: m["name"]) == Enum.sort(listed)

      for %{kind: kind, family_id: family_id} <- connections do
        if kind == :obsidian,
          do: Connections.revoke_device_family(ctx.user.id, family_id),
          else: Connections.revoke_oauth_grant(ctx.user.id, family_id)
      end

      ended = for {"connection_revoked", m} <- events(ctx.user), do: m["name"]
      assert Enum.sort(ended) == Enum.sort(listed)
    end

    test "a device cut off because its token was used twice", ctx do
      tokens = link(ctx, "Laptop")
      assert {:ok, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)

      Repo.update_all(
        from(t in DeviceRefreshToken, where: not is_nil(t.revoked_at)),
        set: [revoked_at: DateTime.add(DateTime.utc_now(:second), -3600)]
      )

      assert {:error, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)

      assert [_, {"connection_revoked", %{"name" => "Laptop", "type" => "device"}}] =
               events(ctx.user)
    end

    test "a vault delete that takes its device", ctx do
      link(ctx, "Laptop")
      assert :ok = Connections.revoke_by_vault(ctx.user.id, ctx.vault.id)
      assert [_, {"connection_revoked", %{"type" => "device"}}] = events(ctx.user)
    end

    test "signing out everywhere", ctx do
      link(ctx, "Laptop")
      Accounts.revoke_all_user_tokens(ctx.user)
      assert [_, {"connection_revoked", %{"type" => "device"}}] = events(ctx.user)
    end

    test "an API key created, then revoked", ctx do
      {:ok, raw_key, key} = Accounts.create_api_key(ctx.user, "ci")
      assert events(ctx.user) == [{"api_key_created", %{"name" => "ci"}}]

      assert :ok = Accounts.revoke_api_key(ctx.user, key.id)
      assert {:error, :not_found} = Accounts.revoke_api_key(ctx.user, key.id)

      assert [_, {"api_key_revoked", %{"name" => "ci"}}] = events(ctx.user)
      refute inspect(stored(ctx.user), structs: false, limit: :infinity) =~ raw_key
    end

    test "an API key ended by a vault purge", ctx do
      bypass = Bypass.open()
      Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
      on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

      Bypass.stub(bypass, :any, :any, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, ~s({"result":true,"status":"ok"}))
      end)

      {:ok, _, key} = Accounts.create_api_key(ctx.user, "one-vault")

      Repo.insert_all("api_key_vaults", [
        %{api_key_id: Ecto.UUID.dump!(key.id), vault_id: Ecto.UUID.dump!(ctx.vault.id)}
      ])

      Repo.update_all(
        from(v in Vault, where: v.id == ^ctx.vault.id),
        [set: [deleted_at: DateTime.add(DateTime.utc_now(:second), -31, :day)]],
        skip_tenant_check: true
      )

      assert :ok = CleanupVault.perform_cleanup(ctx.vault.id, ctx.user.id)
      assert {"api_key_revoked", %{"name" => "one-vault"}} in events(ctx.user)
    end

    test "a refused key records nothing", ctx do
      assert {:error, :invalid_access} =
               Accounts.create_api_key(
                 ctx.user,
                 "ci",
                 {%{Ecto.UUID.generate() => "read"}, "none"}
               )

      assert events(ctx.user) == []
    end

    test "inside a transaction: only once it commits", ctx do
      assert {:error, :undone} =
               Repo.transaction_after_commit(fn ->
                 {:ok, _, _} = Accounts.create_api_key(ctx.user, "ci")
                 Repo.rollback(:undone)
               end)

      assert events(ctx.user) == []
    end
  end

  describe "the database refuses the event" do
    setup do
      # Undone with the test's own transaction.
      Repo.query!("ALTER TABLE security_events ADD CONSTRAINT refuse CHECK (false) NOT VALID")
      :ok
    end

    test "every access change still happens, and each miss is logged", ctx do
      log =
        capture_log(fn ->
          assert {client, _, {:ok, %{refresh_token: _}}} = connect(ctx.user, "Claude")
          assert :ok = Connections.revoke_oauth_family(ctx.user.id, client.client_id, nil)

          tokens = link(ctx, "Secret laptop")
          assert {:ok, _} = DeviceFlow.refresh_access_token(tokens.refresh_token)
          assert :ok = Connections.revoke_device_family(ctx.user.id, device_family(ctx.user))

          assert {:ok, _, key} = Accounts.create_api_key(ctx.user, "Secret key")
          assert :ok = Accounts.revoke_api_key(ctx.user, key.id)
          assert Accounts.list_api_keys(ctx.user) == []
        end)

      assert length(String.split(log, "security_event_write_failed")) == 7
      refute log =~ "Secret"
      assert stored(ctx.user) == []
    end
  end

  describe "list/2" do
    test "the caller's own events only, newest first, a page at a time", ctx do
      other = insert(:user)
      {:ok, _, _} = Accounts.create_api_key(other, "theirs")
      for n <- 1..5, do: {:ok, _, _} = Accounts.create_api_key(ctx.user, "k#{n}")

      assert {:ok, %{events: first, next_cursor: cursor}} =
               SecurityEvents.list(ctx.user, limit: 2)

      assert Enum.map(first, & &1.name) == ["k5", "k4"]

      assert {:ok, %{events: rest, next_cursor: nil}} =
               SecurityEvents.list(ctx.user, limit: 10, cursor: cursor)

      assert Enum.map(rest, & &1.name) == ["k3", "k2", "k1"]
      assert {:error, :invalid_cursor} = SecurityEvents.list(other, cursor: cursor)
    end

    test "under the enforced policy another user's rows are invisible and unwritable", ctx do
      other = insert(:user)
      {:ok, _, _} = Accounts.create_api_key(ctx.user, "mine")
      {:ok, _, _} = Accounts.create_api_key(other, "theirs")

      # No filter on user_id: only the policy decides.
      assert {:returned, ["mine"]} =
               as_prod_role(fn ->
                 Repo.with_tenant!(ctx.user.id, fn ->
                   Enum.map(Repo.all(Event), & &1.metadata["name"])
                 end)
               end)

      assert {:raised, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               as_prod_role(fn ->
                 Repo.with_tenant!(ctx.user.id, fn ->
                   Repo.insert_all(Event, [%{user_id: other.id, kind: "x", metadata: %{}}])
                 end)
               end)
    end

    test "recording and listing work under the enforced policy", ctx do
      as_prod_role_committing(fn ->
        {:ok, _, _} = Accounts.create_api_key(ctx.user, "ci")
        assert {:ok, %{events: [%{name: "ci"}]}} = SecurityEvents.list(ctx.user)
      end)
    end
  end

  test "deleting the account deletes its events", ctx do
    {:ok, _, _} = Accounts.create_api_key(ctx.user, "ci")
    link(ctx, "Laptop")
    other = insert(:user)
    {:ok, _, _} = Accounts.create_api_key(other, "theirs")

    assert :ok = Lifecycle.hard_delete(ctx.user, :user)

    assert stored(ctx.user) == []
    assert [_] = stored(other)
  end

  describe "retention" do
    defp aged(user, name, days) do
      Repo.insert_all(
        Event,
        [
          %{
            user_id: user.id,
            kind: "api_key_created",
            metadata: %{"name" => name},
            inserted_at: DateTime.add(DateTime.utc_now(), -days, :day)
          }
        ],
        skip_tenant_check: true
      )
    end

    test "the hourly prune drops events past 90 days, for every user", ctx do
      other = insert(:user)
      aged(ctx.user, "old", 91)
      aged(ctx.user, "kept", 89)
      aged(other, "old", 91)

      assert {:ok, _} = AnalyticsEventsPrune.perform(%Oban.Job{})

      assert [{_, %{"name" => "kept"}}] = events(ctx.user)
      assert events(other) == []
    end
  end
end
