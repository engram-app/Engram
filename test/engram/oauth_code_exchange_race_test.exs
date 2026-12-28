defmodule Engram.OAuthCodeExchangeRaceTest do
  @moduledoc """
  Exchanges of one authorization code on REAL, separately committing
  connections (see `Engram.RealConnections`): the code is marked used and
  its first refresh token stored together, or neither is.

  Determinism comes from a row lock, not timing: a holder takes the row, the
  exchanges queue behind it (seen in `pg_stat_activity`), and only then does
  the holder commit.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Engram.Factory
  import Engram.OAuthHelpers, only: [code_from_redirect: 1, pkce_pair: 0]
  import Engram.RealConnections

  alias Engram.OAuth
  alias Engram.OAuth.RefreshToken
  alias Engram.Repo

  setup do
    checkout!()
    user = insert(:user)

    {:ok, client} =
      OAuth.register_client(%{
        "redirect_uris" => ["https://claude.ai/api/mcp/auth_callback"],
        "client_name" => "Claude"
      })

    on_exit(fn -> cleanup(user.id, client.client_id) end)
    with_code(%{user: user, client: client}, :all)
  end

  # `ctx` with a new code for `selection` and the params that exchange it.
  defp with_code(%{user: user, client: client} = ctx, selection) do
    {verifier, challenge} = pkce_pair()

    {:ok, validated} =
      OAuth.validate_authorization_request(%{
        "client_id" => client.client_id,
        "redirect_uri" => hd(client.redirect_uris),
        "response_type" => "code",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "scope" => "mcp"
      })

    {:ok, url} = OAuth.mint_authorization_code(user, validated, selection, nil)
    code = code_from_redirect(url)

    params = %{
      "code" => code,
      "redirect_uri" => hd(client.redirect_uris),
      "client_id" => client.client_id,
      "code_verifier" => verifier
    }

    Map.merge(ctx, %{code: code, params: params})
  end

  defp cleanup(user_id, client_id) do
    checkout!()
    uid = Ecto.UUID.dump!(user_id)
    Repo.query!("DELETE FROM oauth_refresh_tokens WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM oauth_authorization_codes WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM oauth_clients WHERE client_id = $1", [Ecto.UUID.dump!(client_id)])
    Repo.query!("DELETE FROM vaults WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM users WHERE id = $1", [uid])
    Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = $1", [user_id])
  end

  defp hold_row(sql, id) do
    hold(fn -> %{num_rows: 1} = Repo.query!(sql, [Ecto.UUID.dump!(id)]) end)
  end

  defp hold_code(ctx) do
    hold_row(
      "SELECT id FROM oauth_authorization_codes WHERE id = $1 FOR UPDATE",
      code_row(ctx).id
    )
  end

  defp exchange(ctx), do: async(fn -> OAuth.exchange_authorization_code(ctx.params) end)

  defp code_row(ctx) do
    {:ok, row} = OAuth.get_authorization_code_by_raw(ctx.code)
    row
  end

  defp tokens(ctx) do
    Repo.all(from(r in RefreshToken, where: r.user_id == ^ctx.user.id), skip_tenant_check: true)
  end

  defp announced(ctx) do
    %{rows: [[n]]} =
      Repo.query!("SELECT count(*) FROM oban_jobs WHERE args->>'user_id' = $1", [ctx.user.id])

    n
  end

  # The token cannot be stored: its owner's row is locked past the timeout.
  test "a failed token write leaves the code usable", ctx do
    holder = hold_row("SELECT id FROM users WHERE id = $1 FOR UPDATE", ctx.user.id)
    Repo.query!("SET lock_timeout = '200ms'")

    try do
      assert_raise Postgrex.Error, ~r/lock_not_available/, fn ->
        OAuth.exchange_authorization_code(ctx.params)
      end
    after
      Repo.query!("RESET lock_timeout")
      release(holder)
    end

    assert code_row(ctx).consumed_at == nil
    assert tokens(ctx) == []
    assert announced(ctx) == 0

    assert {:ok, _} = OAuth.exchange_authorization_code(ctx.params)
    assert [%{revoked_at: nil}] = tokens(ctx)
    assert announced(ctx) == 1
  end

  test "two exchanges that both read the code unused give one token", ctx do
    holder = hold_code(ctx)
    exchanges = for _ <- 1..2, do: exchange(ctx)

    await_lock_waiters(2)
    release(holder)

    results = Task.await_many(exchanges, 20_000)
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, {:invalid_grant, :code_consumed}} in results
    assert [%{revoked_at: nil}] = tokens(ctx)
    assert announced(ctx) == 1
  end

  # The exchange got past every check and is storing the token. The account
  # delete must wait for it and end the new grant, not miss it.
  test "an account deleted during an exchange keeps no live grant", ctx do
    holder = hold_code(ctx)
    exchange = exchange(ctx)
    await_lock_waiters(1)
    delete = async(fn -> Engram.Accounts.soft_delete_user(ctx.user) end)
    # Not asserted: without the shared lock the delete finishes here instead.
    _ = Task.yield(delete, 500)
    release(holder)

    assert {:ok, _} = Task.await(exchange, 20_000)
    assert {:ok, _} = Task.await(delete, 20_000)
    assert [%{revoked_at: %DateTime{}}] = tokens(ctx)
  end

  # The purge of a deleted vault holds its row and then asks for the grant
  # lock, so an exchange, which holds that lock, must not wait for the row.
  test "an exchange does not wait for a purge of a deleted vault it lists", ctx do
    gone = insert(:vault, user: ctx.user)
    left = insert(:vault, user: ctx.user)
    ctx = with_code(ctx, [gone.id, left.id])
    {:ok, _} = Engram.Vaults.delete_vault(ctx.user, gone.id)

    purge =
      hold(
        fn ->
          Repo.query!("SELECT id FROM vaults WHERE id = $1 FOR UPDATE", [
            Ecto.UUID.dump!(gone.id)
          ])
        end,
        fn ->
          Engram.Connections.drop_vault_from_grants(ctx.user.id, gone.id, cause: :vault_purged)
        end
      )

    exchange = exchange(ctx)
    result = Task.yield(exchange, 5_000) || Task.shutdown(exchange, :brutal_kill)
    release(purge)

    assert {:ok, {:ok, _}} = result
    assert [%{vault_ids: [id], vault_id: id, revoked_at: nil}] = tokens(ctx)
    assert id == left.id
  end

  # No path in the app does this without the grant lock; a row removed by hand
  # still gets the refusal, not a crash.
  test "an account row removed while an exchange waits: refused", ctx do
    holder = hold_row("DELETE FROM users WHERE id = $1", ctx.user.id)
    exchange = exchange(ctx)
    await_lock_waiters(1)
    release(holder)

    assert {:error, {:invalid_grant, :user_not_found}} = Task.await(exchange, 20_000)
    assert tokens(ctx) == []
    assert announced(ctx) == 0
  end
end
