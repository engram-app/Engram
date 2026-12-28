defmodule Engram.OAuthCodeExchangeRaceTest do
  @moduledoc """
  Exchanges of one authorization code on REAL, separately committing
  connections (see `Engram.OAuthRotationRaceTest`): the code is marked used and
  its first refresh token stored together, or neither is.

  Determinism comes from a row lock, not timing: a holder takes the row, the
  exchanges queue behind it (seen in `pg_stat_activity`), and only then does
  the holder commit.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Engram.Factory
  import Engram.OAuthHelpers, only: [code_from_redirect: 1, pkce_pair: 0]

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.OAuth
  alias Engram.OAuth.RefreshToken
  alias Engram.Repo

  setup do
    real_checkout!()
    user = insert(:user)

    {:ok, client} =
      OAuth.register_client(%{
        "redirect_uris" => ["https://claude.ai/api/mcp/auth_callback"],
        "client_name" => "Claude"
      })

    on_exit(fn -> cleanup(user.id, client.client_id) end)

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

    {:ok, url} = OAuth.mint_authorization_code(user, validated, :all, nil)
    code = code_from_redirect(url)

    params = %{
      "code" => code,
      "redirect_uri" => hd(client.redirect_uris),
      "client_id" => client.client_id,
      "code_verifier" => verifier
    }

    %{user: user, code: code, params: params}
  end

  defp real_checkout! do
    case Sandbox.checkout(Repo, sandbox: false) do
      :ok -> :ok
      {:already, :owner} -> :ok
    end
  end

  defp cleanup(user_id, client_id) do
    real_checkout!()
    uid = Ecto.UUID.dump!(user_id)
    Repo.query!("DELETE FROM oauth_refresh_tokens WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM oauth_authorization_codes WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM oauth_clients WHERE client_id = $1", [Ecto.UUID.dump!(client_id)])
    Repo.query!("DELETE FROM users WHERE id = $1", [uid])
    Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = $1", [user_id])
  end

  # Locks one row in a transaction that stays open until `release/1`.
  defp hold(sql, id) do
    test = self()

    holder =
      Task.async(fn ->
        real_checkout!()

        Repo.transaction(fn ->
          %{num_rows: 1} = Repo.query!(sql, [Ecto.UUID.dump!(id)])
          send(test, :locked)

          receive do
            :commit -> :ok
          after
            15_000 -> Repo.rollback(:test_timeout)
          end
        end)
      end)

    assert_receive :locked, 5_000
    holder
  end

  defp release(holder) do
    send(holder.pid, :commit)
    Task.await(holder)
  end

  defp await_lock_waiters(n, deadline \\ System.monotonic_time(:millisecond) + 10_000) do
    %{rows: [[waiting]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
      )

    cond do
      waiting >= n -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("only #{waiting} of #{n} blocked")
      true -> Process.sleep(10) && await_lock_waiters(n, deadline)
    end
  end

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
    holder = hold("SELECT id FROM users WHERE id = $1 FOR UPDATE", ctx.user.id)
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
    holder =
      hold(
        "SELECT id FROM oauth_authorization_codes WHERE id = $1 FOR UPDATE",
        code_row(ctx).id
      )

    exchanges =
      for _ <- 1..2 do
        Task.async(fn ->
          real_checkout!()
          OAuth.exchange_authorization_code(ctx.params)
        end)
      end

    await_lock_waiters(2)
    release(holder)

    results = Task.await_many(exchanges, 20_000)
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, {:invalid_grant, :code_consumed}} in results
    assert [%{revoked_at: nil}] = tokens(ctx)
    assert announced(ctx) == 1
  end
end
