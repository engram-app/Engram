defmodule Engram.OAuthCodeRefusalTest do
  @moduledoc """
  What an authorization code gives when its account or vaults changed between
  the consent and the exchange. The races are in `Engram.OAuthCodeExchangeRaceTest`.
  """
  use Engram.DataCase, async: true
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import Engram.OAuthHelpers, only: [code_from_redirect: 1, pkce_pair: 0]

  alias Engram.{Accounts, OAuth, Vaults}
  alias Engram.OAuth.{AuthorizationCode, RefreshToken}
  alias Engram.Workers.ConnectionCreated

  setup do
    user = insert(:user)

    {:ok, client} =
      OAuth.register_client(%{"redirect_uris" => ["https://claude.ai/api/mcp/auth_callback"]})

    %{user: user, client: client}
  end

  defp params(ctx, selection) do
    {verifier, challenge} = pkce_pair()

    {:ok, validated} =
      OAuth.validate_authorization_request(%{
        "client_id" => ctx.client.client_id,
        "redirect_uri" => hd(ctx.client.redirect_uris),
        "response_type" => "code",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "scope" => "mcp"
      })

    {:ok, url} = OAuth.mint_authorization_code(ctx.user, validated, selection, nil)

    %{
      "code" => code_from_redirect(url),
      "client_id" => ctx.client.client_id,
      "code_verifier" => verifier
    }
  end

  defp exchange(params), do: OAuth.exchange_authorization_code(params)

  defp scope(%{access_token: token}) do
    {:ok, claims} = Accounts.grant_claims(token)
    Engram.Permissions.from_claims(claims)
  end

  # No token, no queued notice, and the code still unused.
  defp assert_refused(ctx, params, reason) do
    assert {:error, {:invalid_grant, ^reason}} = exchange(params)

    refute Repo.exists?(from(r in RefreshToken, where: r.user_id == ^ctx.user.id),
             skip_tenant_check: true
           )

    refute_enqueued(worker: ConnectionCreated)

    refute Repo.exists?(
             from(c in AuthorizationCode,
               where: c.user_id == ^ctx.user.id and not is_nil(c.consumed_at)
             ),
             skip_tenant_check: true
           )
  end

  describe "refused" do
    test "a list whose only vault was deleted", ctx do
      vault = insert(:vault, user: ctx.user)
      params = params(ctx, [vault.id])
      {:ok, _} = Vaults.delete_vault(ctx.user, vault.id)
      assert_refused(ctx, params, :vault_deleted)
    end

    test "access levels whose only vault was deleted", ctx do
      vault = insert(:vault, user: ctx.user)
      params = params(ctx, {%{vault.id => "write"}, "none"})
      {:ok, _} = Vaults.delete_vault(ctx.user, vault.id)
      assert_refused(ctx, params, :vault_deleted)
    end

    test "a suspended account", ctx do
      params = params(ctx, :all)
      # Warm: the exchange must not trust the cached, not yet suspended, user.
      _ = Accounts.get_user(ctx.user.id)
      suspend(ctx.user)
      assert_refused(ctx, params, :user_suspended)
    end

    test "a deleted account", ctx do
      params = params(ctx, :all)
      _ = Accounts.get_user(ctx.user.id)
      ctx.user |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update!()
      assert_refused(ctx, params, :user_deleted)
    end
  end

  describe "still issued" do
    test "every vault, for a user who has none yet", ctx do
      assert {:ok, response} = exchange(params(ctx, :all))
      assert scope(response) == :all
    end

    test "every vault, or new vaults only, after the last vault was deleted", ctx do
      vault = insert(:vault, user: ctx.user)
      all = params(ctx, :all)
      new = params(ctx, {%{}, "read"})
      {:ok, _} = Vaults.delete_vault(ctx.user, vault.id)

      assert {:ok, response} = exchange(all)
      assert scope(response) == :all
      assert {:ok, response} = exchange(new)
      assert %{vaults: vaults, default: :read} = scope(response)
      assert vaults == %{}
    end

    test "a list with one vault left, for that vault only", ctx do
      gone = insert(:vault, user: ctx.user)
      left = insert(:vault, user: ctx.user)
      params = params(ctx, [gone.id, left.id])
      {:ok, _} = Vaults.delete_vault(ctx.user, gone.id)

      assert {:ok, response} = exchange(params)
      assert Engram.Permissions.level(scope(response), left) == :write
      assert Engram.Permissions.level(scope(response), gone) == :none

      assert [%{vault_ids: [id], vault_id: id}] =
               Repo.all(from(r in RefreshToken, where: r.user_id == ^ctx.user.id),
                 skip_tenant_check: true
               )

      assert id == left.id
    end

    test "a refresh, once the account is suspended", ctx do
      {:ok, %{refresh_token: raw}} = exchange(params(ctx, :all))
      suspend(ctx.user)
      assert {:ok, _} = OAuth.rotate_refresh_token(raw, ctx.client.client_id)
    end
  end

  defp suspend(user),
    do: user |> Ecto.Changeset.change(suspended_at: DateTime.utc_now()) |> Repo.update!()
end
