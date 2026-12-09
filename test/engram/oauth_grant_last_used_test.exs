defmodule Engram.OAuthGrantLastUsedTest do
  # oauth_refresh_tokens.last_used_at was only written when a token was
  # minted or rotated, so a grant used daily through MCP access tokens showed
  # a stale "last used". Resolving an access token's grant now stamps it, at
  # most once an hour per grant per node.
  use EngramWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.OAuthHelpers, only: [code_from_redirect: 1, pkce_pair: 0]

  alias Engram.{OAuth, Vaults}
  alias Engram.OAuth.RefreshToken
  alias Engram.QueryRecorder
  alias Engram.Repo

  @redirect "https://client.example/cb"

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    user = ensure_external_id(user)
    {:ok, a, _} = Vaults.register_vault(user, "A", Ecto.UUID.generate())

    {:ok, client} =
      OAuth.register_client(%{"redirect_uris" => [@redirect], "client_name" => "Client"})

    {verifier, challenge} = pkce_pair()

    {:ok, validated} =
      OAuth.validate_authorization_request(%{
        "client_id" => client.client_id,
        "redirect_uri" => @redirect,
        "response_type" => "code",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "scope" => "mcp"
      })

    {:ok, url} =
      OAuth.mint_authorization_code(user, validated, %{"vault_ids" => [a.id]}, nil)

    {:ok, tokens} =
      OAuth.exchange_authorization_code(%{
        "code" => code_from_redirect(url),
        "redirect_uri" => @redirect,
        "client_id" => client.client_id,
        "code_verifier" => verifier
      })

    {:ok, claims} = Engram.Token.verify(tokens.access_token)
    Engram.Cache.clear_local(:oauth_grant_used)
    %{claims: claims, gid: claims["gid"]}
  end

  defp stamps(gid),
    do: Repo.all(from(t in RefreshToken, where: t.family_id == ^gid, select: t.last_used_at))

  defp age(gid, hours) do
    old = DateTime.add(DateTime.utc_now(), -hours, :hour)
    Repo.update_all(from(t in RefreshToken, where: t.family_id == ^gid), set: [last_used_at: old])
    Engram.Cache.clear_local(:oauth_grant_used)
    # The cached grant carries the row's stamp a cold node seeds from.
    Engram.Cache.clear_local(:oauth_grant)
    old
  end

  test "resolving the grant renews a stale last_used_at", %{claims: claims, gid: gid} do
    old = age(gid, 48)
    assert {:ok, _} = OAuth.expand_claims(claims)
    assert Enum.any?(stamps(gid), &(DateTime.compare(&1, old) == :gt))
  end

  # A node with an empty `:oauth_grant_used` cache (every node after a deploy)
  # must trust the stamp already on the row, as `touch_api_key` does, or every
  # active grant costs one write transaction per node per deploy.
  test "a cold node trusts a fresh stamp on the row", %{claims: claims, gid: gid} do
    recent = DateTime.add(DateTime.utc_now(), -5, :minute)

    Repo.update_all(from(t in RefreshToken, where: t.family_id == ^gid),
      set: [last_used_at: recent]
    )

    Engram.Cache.clear_local(:oauth_grant_used)
    Engram.Cache.clear_local(:oauth_grant)

    {_, qs} = QueryRecorder.record(fn -> {:ok, _} = OAuth.expand_claims(claims) end)
    assert Enum.filter(qs, &(&1.sql =~ ~r/^UPDATE "oauth_refresh_tokens"/)) == []
  end

  test "a second call within the hour writes nothing", %{claims: claims, gid: gid} do
    age(gid, 48)
    {:ok, _} = OAuth.expand_claims(claims)

    {_, qs} = QueryRecorder.record(fn -> {:ok, _} = OAuth.expand_claims(claims) end)
    assert Enum.filter(qs, &(&1.sql =~ ~r/^UPDATE "oauth_refresh_tokens"/)) == []
  end
end
