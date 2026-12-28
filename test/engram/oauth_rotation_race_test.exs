defmodule Engram.OAuthRotationRaceTest do
  @moduledoc """
  Refresh-token rotation races on REAL, separately committing connections
  (review of #1974).

  `Engram.DataCase` runs a test and every task it spawns on one sandbox
  connection inside one transaction, so concurrent rotations there are
  serialized and the race they guard against never happens. These tests run
  on `Engram.RealConnections` instead, so writes commit and row locks really
  block. The rows outlive the test, hence the cleanup.

  Determinism comes from a row lock, not timing: a holder takes `FOR UPDATE`
  on the refresh token, every rotation reads the live row and then blocks on
  its UPDATE, and only once all of them are waiting (seen in
  `pg_stat_activity`) does the holder commit.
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

    {:ok, %{refresh_token: raw}} =
      OAuth.exchange_authorization_code(%{
        "code" => code_from_redirect(url),
        "redirect_uri" => hd(client.redirect_uris),
        "client_id" => client.client_id,
        "code_verifier" => verifier
      })

    %{user: user, client_id: client.client_id, raw: raw}
  end

  defp cleanup(user_id, client_id) do
    checkout!()
    uid = Ecto.UUID.dump!(user_id)
    Repo.query!("DELETE FROM oauth_refresh_tokens WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM oauth_authorization_codes WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM oauth_clients WHERE client_id = $1", [Ecto.UUID.dump!(client_id)])
    Repo.query!("DELETE FROM users WHERE id = $1", [uid])
    # The exchange's ConnectionCreated job committed too; left behind it shows
    # up in every later all_enqueued/1 on this database.
    delete_jobs(user_id)
  end

  # Holds FOR UPDATE on the token row in its own transaction until told to
  # commit; `before_commit` runs inside that transaction first.
  defp hold_row_lock(raw, before_commit \\ nil) do
    hash = Engram.Crypto.sha256_hex(raw)

    hold(
      fn ->
        Repo.query!("SELECT id FROM oauth_refresh_tokens WHERE token_hash = $1 FOR UPDATE", [hash])
      end,
      before_commit
    )
  end

  defp rotate_concurrently(raw, client_id, n) do
    tasks =
      for _ <- 1..n do
        async(fn ->
          OAuth.rotate_refresh_token(raw, client_id)
        end)
      end

    {tasks, fn -> Task.await_many(tasks, 20_000) end}
  end

  defp live(user) do
    Repo.aggregate(
      from(r in RefreshToken,
        where: r.user_id == ^user.id and is_nil(r.consumed_at) and is_nil(r.revoked_at)
      ),
      :count,
      skip_tenant_check: true
    )
  end

  for n <- [2, 3, 5] do
    test "#{n} rotations that all read the live token all succeed, leaving one live token",
         ctx do
      holder = hold_row_lock(ctx.raw)
      {_tasks, await} = rotate_concurrently(ctx.raw, ctx.client_id, unquote(n))

      await_lock_waiters(unquote(n))
      release(holder)

      results = await.()
      assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
      assert live(ctx.user) == 1
    end
  end

  # A Disconnect committing between the rotation's read and its UPDATE must
  # stop it: the token is revoked, so no successor may be minted.
  test "a revoke that commits after the read stops the rotation", ctx do
    hash = Engram.Crypto.sha256_hex(ctx.raw)

    holder =
      hold_row_lock(ctx.raw, fn ->
        Repo.query!("UPDATE oauth_refresh_tokens SET revoked_at = now() WHERE token_hash = $1", [
          hash
        ])
      end)

    {_tasks, await} = rotate_concurrently(ctx.raw, ctx.client_id, 1)
    await_lock_waiters(1)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        release(holder)

        # Third review #4: a revoked token is reported as revoked, not as reuse
        # (theft), and leaves no reuse line.
        assert [{:error, {:invalid_grant, :refresh_token_revoked}}] = await.()
      end)

    refute log =~ "oauth_refresh_reuse"
    assert live(ctx.user) == 0
  end

  # Third review #5: a Disconnect racing a rotation must not leave the
  # successor the rotation minted live. The rotation is parked holding the
  # token, the Disconnect queued behind it; whichever order they commit in,
  # nothing in the grant is live afterwards.
  test "a Disconnect racing a rotation leaves no live token", ctx do
    holder = hold_row_lock(ctx.raw)
    {_tasks, await_rotation} = rotate_concurrently(ctx.raw, ctx.client_id, 1)
    await_lock_waiters(1)

    disconnect =
      async(fn ->
        Engram.Connections.revoke_oauth_family(ctx.user.id, row_client_id(ctx.raw), nil)
      end)

    await_lock_waiters(2)
    release(holder)

    assert [{:ok, _}] = await_rotation.()
    assert :ok = Task.await(disconnect)
    assert live(ctx.user) == 0
  end

  # Fifth review #3: rotation takes the grant lock, then the presented row,
  # then the family's rows. A revoke that locked rows without the grant lock
  # could hold one a rotation wants while waiting for one it holds: Postgres
  # aborts a side and `{:ok, _} = Repo.transaction` raises. So a revoke takes
  # the grant lock first and touches no row until it has it.
  test "a revoke waits for the grant lock before locking any row", ctx do
    holder = hold(fn -> OAuth.lock_grants!(ctx.user.id) end)

    disconnect =
      async(fn ->
        Engram.Connections.revoke_oauth_family(ctx.user.id, row_client_id(ctx.raw), nil)
      end)

    await_lock_waiters(1)

    # The waiting revoke holds no row lock.
    hash = Engram.Crypto.sha256_hex(ctx.raw)

    Repo.transaction(fn ->
      Repo.query!(
        "SELECT id FROM oauth_refresh_tokens WHERE token_hash = $1 FOR UPDATE NOWAIT",
        [hash]
      )
    end)

    release(holder)
    assert :ok = Task.await(disconnect)
    assert live(ctx.user) == 0
  end

  # Sixth review #7: cleanup_expired's DELETEs locked rows in heap order with
  # no grant lock, so against a revoke (grant lock, then rows by id) the two
  # could each hold a row the other wanted: a deadlock. Cleanup follows the
  # revoke's order: grant locks first, no row touched until it has them.
  test "cleanup waits for the grant lock before locking any row", ctx do
    hash = Engram.Crypto.sha256_hex(ctx.raw)
    long_ago = DateTime.add(DateTime.utc_now(:second), -30 * 24 * 3600, :second)

    Repo.query!("UPDATE oauth_refresh_tokens SET expires_at = $1 WHERE token_hash = $2", [
      long_ago,
      hash
    ])

    holder = hold(fn -> OAuth.lock_grants!(ctx.user.id) end)

    cleanup =
      async(fn ->
        OAuth.cleanup_expired()
      end)

    await_lock_waiters(1)

    # The waiting cleanup holds no row lock.
    Repo.transaction(fn ->
      Repo.query!(
        "SELECT id FROM oauth_refresh_tokens WHERE token_hash = $1 FOR UPDATE NOWAIT",
        [hash]
      )
    end)

    release(holder)
    assert {n, nil} = Task.await(cleanup)
    assert n >= 1

    refute Repo.exists?(from(r in RefreshToken, where: r.token_hash == ^hash),
             skip_tenant_check: true
           )
  end

  # An edit from Settings and a refresh in flight at once: whichever takes the
  # grant lock first, the grant ends with the edit's access. A rotation that
  # copied the pre-edit row after the edit committed would restore it.
  test "an access edit racing a rotation keeps the edit", ctx do
    vault = insert(:vault, user: ctx.user)
    uid = Ecto.UUID.dump!(ctx.user.id)

    on_exit(fn ->
      checkout!()
      Repo.query!("DELETE FROM vaults WHERE user_id = $1", [uid])
    end)

    hash = Engram.Crypto.sha256_hex(ctx.raw)

    family_id =
      Repo.one!(from(r in RefreshToken, where: r.token_hash == ^hash, select: r.family_id),
        skip_tenant_check: true
      )

    holder = hold(fn -> OAuth.lock_grants!(ctx.user.id) end)

    edit =
      async(fn ->
        Engram.Connections.update_oauth_grant_access(
          ctx.user,
          ctx.client_id,
          family_id,
          {%{vault.id => "read"}, "none"}
        )
      end)

    await_lock_waiters(1)
    # The edit is blocked on the grant lock, not done.
    assert Task.yield(edit, 50) == nil

    rotation =
      async(fn ->
        OAuth.rotate_refresh_token(ctx.raw, ctx.client_id)
      end)

    release(holder)
    assert :ok = Task.await(edit)
    assert {:ok, rotated} = Task.await(rotation)

    {:ok, claims} = Engram.Accounts.grant_claims(rotated.access_token)
    assert Engram.Permissions.level(Engram.Permissions.from_claims(claims), vault) == :read

    {:ok, next} = OAuth.rotate_refresh_token(rotated.refresh_token, ctx.client_id)
    {:ok, claims} = Engram.Accounts.grant_claims(next.access_token)
    assert Engram.Permissions.level(Engram.Permissions.from_claims(claims), vault) == :read
  end

  defp row_client_id(raw) do
    hash = Engram.Crypto.sha256_hex(raw)

    Repo.one!(from(r in RefreshToken, where: r.token_hash == ^hash, select: r.client_id),
      skip_tenant_check: true
    )
  end
end
