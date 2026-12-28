defmodule Engram.DeviceRefreshRaceTest do
  @moduledoc """
  Device refresh vs revoke races, and overlapping uses of one device link
  code, on REAL, separately committing connections (#2231 review).

  `Engram.DataCase` runs a test and its tasks on one sandbox connection, so
  races there are serialized away. These check out with `sandbox: false`
  (as `Engram.OAuthRotationRaceTest` does), so writes commit and row locks
  really block. Rows outlive the test, hence the cleanup.

  Determinism comes from a row lock, not timing: a holder takes `FOR UPDATE`
  on the device token, the racers queue behind it (seen in
  `pg_stat_activity`), and only then does the holder commit.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Engram.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Auth.{DeviceAuthorization, DeviceFlow, DeviceRefreshToken, RefreshLeeway}
  alias Engram.Crypto.OneTimeToken
  alias Engram.Repo
  alias Engram.ServiceConfig

  setup do
    real_checkout!()
    user = insert(:user)
    vault = insert(:vault, user: user)
    raw = "engram_rt_race_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    token =
      insert(:device_refresh_token,
        user: user,
        vault: vault,
        token_hash: Engram.Crypto.sha256_hex(raw)
      )

    on_exit(fn -> cleanup(user.id) end)
    %{user: user, vault: vault, raw: raw, family_id: token.family_id}
  end

  defp real_checkout! do
    case Sandbox.checkout(Repo, sandbox: false) do
      :ok -> :ok
      {:already, :owner} -> :ok
    end
  end

  defp cleanup(user_id) do
    real_checkout!()
    uid = Ecto.UUID.dump!(user_id)
    Repo.query!("DELETE FROM device_refresh_tokens WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM vaults WHERE user_id = $1", [uid])
    Repo.query!("DELETE FROM users WHERE id = $1", [uid])
  end

  defp hold_row_lock(raw) do
    hash = Engram.Crypto.sha256_hex(raw)

    hold(fn ->
      Repo.query!("SELECT id FROM device_refresh_tokens WHERE token_hash = $1 FOR UPDATE", [hash])
    end)
  end

  # Runs `fun` in a transaction that stays open until it is sent `:commit`.
  defp hold(fun) do
    test = self()

    holder =
      Task.async(fn ->
        real_checkout!()

        Repo.transaction(fn ->
          fun.()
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

  defp lock_waiters do
    %{rows: [[n]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
      )

    n
  end

  defp await_lock_waiters(n, deadline \\ System.monotonic_time(:millisecond) + 10_000) do
    cond do
      lock_waiters() >= n ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("only #{lock_waiters()} of #{n} blocked")

      true ->
        Process.sleep(10) && await_lock_waiters(n, deadline)
    end
  end

  defp async_real(fun) do
    Task.async(fn ->
      real_checkout!()
      fun.()
    end)
  end

  defp live(family_id) do
    Repo.aggregate(
      from(rt in DeviceRefreshToken, where: rt.family_id == ^family_id and is_nil(rt.revoked_at)),
      :count
    )
  end

  defp revoke(:disconnect, ctx),
    do: Engram.Connections.revoke_device_family(ctx.user.id, ctx.family_id)

  defp revoke(:vault_delete, ctx),
    do: Engram.Connections.revoke_by_vault(ctx.user.id, ctx.vault.id)

  defp revoke(:logout_everywhere, ctx), do: Engram.Accounts.revoke_all_user_tokens(ctx.user)

  for name <- [:disconnect, :vault_delete, :logout_everywhere] do
    # A refresh that already read the token live, then a revoke: whichever
    # commits first, nothing in the family may be live afterwards.
    test "#{name} racing an in-flight refresh leaves no live token", ctx do
      holder = hold_row_lock(ctx.raw)
      refresh = async_real(fn -> DeviceFlow.refresh_access_token(ctx.raw) end)
      await_lock_waiters(1)

      revoke = async_real(fn -> revoke(unquote(name), ctx) end)
      await_lock_waiters(2)

      send(holder.pid, :commit)
      Task.await(holder)
      Task.await(refresh, 20_000)
      Task.await(revoke, 20_000)

      assert live(ctx.family_id) == 0
    end
  end

  # The leeway's reason to exist: a plugin racing itself (or a lost response
  # and its retry) presents the same token twice at once. Both must succeed:
  # no logout, no deadlock.
  test "two concurrent refreshes of one token both succeed", ctx do
    holder = hold_row_lock(ctx.raw)
    refreshes = for _ <- 1..2, do: async_real(fn -> DeviceFlow.refresh_access_token(ctx.raw) end)
    await_lock_waiters(2)

    send(holder.pid, :commit)
    Task.await(holder)

    results = Task.await_many(refreshes, 20_000)
    assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
    assert live(ctx.family_id) >= 1
  end

  # #3236: a send and its own retry with the client-chosen next token. One
  # rotates, the other is its repeat: one child, no fork, no unique violation.
  test "two concurrent sends of one pair leave a single live token", ctx do
    next = OneTimeToken.raw(prefix: "engram_rt_")
    holder = hold_row_lock(ctx.raw)

    refreshes =
      for _ <- 1..2, do: async_real(fn -> DeviceFlow.refresh_access_token(ctx.raw, next) end)

    await_lock_waiters(2)
    send(holder.pid, :commit)
    Task.await(holder)

    results = Task.await_many(refreshes, 20_000)
    assert Enum.all?(results, &match?({:ok, %{refresh_token: ^next}}, &1)), inspect(results)
    assert live(ctx.family_id) == 1
  end

  test "disconnect racing a repeat of the pair leaves no live token", ctx do
    next = OneTimeToken.raw(prefix: "engram_rt_")
    {:ok, _} = DeviceFlow.refresh_access_token(ctx.raw, next)
    holder = hold_row_lock(next)

    revoke = async_real(fn -> revoke(:disconnect, ctx) end)
    await_lock_waiters(1)
    repeat = async_real(fn -> DeviceFlow.refresh_access_token(ctx.raw, next) end)
    await_lock_waiters(2)

    send(holder.pid, :commit)
    Task.await(holder)
    Task.await(revoke, 20_000)
    assert {:error, :invalid_refresh_token} = Task.await(repeat, 20_000)
    assert live(ctx.family_id) == 0
  end

  # Another user is not behind this user's lock, so only the unique index
  # decides. Losing must refuse, not raise (500), and must not cost `old`.
  test "another user storing the same next first: refused, the old token stays live", ctx do
    next = OneTimeToken.raw(prefix: "engram_rt_")
    other = other_user()

    holder =
      hold(fn ->
        insert(:device_refresh_token,
          user: other.user,
          vault: other.vault,
          token_hash: Engram.Crypto.sha256_hex(next)
        )
      end)

    refresh = async_real(fn -> DeviceFlow.refresh_access_token(ctx.raw, next) end)
    await_lock_waiters(1)
    send(holder.pid, :commit)
    Task.await(holder)

    assert {:error, :invalid_refresh_token} = Task.await(refresh, 20_000)
    assert live(ctx.family_id) == 1
    assert {:ok, _} = DeviceFlow.refresh_access_token(ctx.raw)
  end

  # `old` is deleted while the refresh waits for its owner's lock. `next` is
  # another user's, whose lock was not taken: it must not be rotated.
  test "old deleted before the lock: another user's next is left alone", ctx do
    next = OneTimeToken.raw(prefix: "engram_rt_")
    other = other_user()

    token =
      insert(:device_refresh_token,
        user: other.user,
        vault: other.vault,
        token_hash: Engram.Crypto.sha256_hex(next)
      )

    holder =
      hold(fn ->
        RefreshLeeway.lock_user!(ctx.user.id)
        Repo.delete_all(from(rt in DeviceRefreshToken, where: rt.family_id == ^ctx.family_id))
      end)

    refresh = async_real(fn -> DeviceFlow.refresh_access_token(ctx.raw, next) end)
    await_lock_waiters(1)
    send(holder.pid, :commit)
    Task.await(holder)

    assert {:error, :invalid_refresh_token} = Task.await(refresh, 20_000)

    assert [%{revoked_at: nil}] =
             Repo.all(from(rt in DeviceRefreshToken, where: rt.family_id == ^token.family_id))
  end

  describe "one device link code" do
    setup ctx do
      {:ok, code} = DeviceFlow.start_device_flow("race")

      on_exit(fn ->
        real_checkout!()
        Repo.delete_all(from(da in DeviceAuthorization, where: da.id == ^code.id))
      end)

      # The family of the shared setup is not part of these tests.
      Repo.delete_all(from(rt in DeviceRefreshToken, where: rt.user_id == ^ctx.user.id))
      %{code: code}
    end

    defp approve(ctx), do: DeviceFlow.authorize_device(ctx.code.user_code, ctx.user, ctx.vault.id)
    defp exchange(ctx), do: DeviceFlow.exchange_device_code(ctx.code.device_code)
    defp code_row(ctx), do: Repo.get!(DeviceAuthorization, ctx.code.id)

    # Every use reads the row first and queues behind this lock to write it.
    defp hold_code(ctx, changes) do
      hold(fn ->
        {1, _} =
          Repo.update_all(from(da in DeviceAuthorization, where: da.id == ^ctx.code.id),
            set: changes
          )
      end)
    end

    defp release(holder) do
      send(holder.pid, :commit)
      Task.await(holder)
    end

    defp live_families(ctx) do
      from(rt in DeviceRefreshToken,
        where: rt.user_id == ^ctx.user.id and is_nil(rt.revoked_at),
        select: rt.family_id
      )
      |> Repo.all()
    end

    test "overlapping approvals give one success", ctx do
      holder = hold_code(ctx, vault_name: "held")
      approvals = for _ <- 1..2, do: async_real(fn -> approve(ctx) end)
      await_lock_waiters(2)
      release(holder)

      results = Task.await_many(approvals, 20_000)
      assert Enum.count(results, &match?({:ok, %{status: "authorized"}}, &1)) == 1
      assert {:error, :not_found_or_expired} in results
    end

    test "a late approval leaves a used code used, its expiry unchanged", ctx do
      expires_at = DateTime.add(DateTime.utc_now(:second), 42)

      holder =
        hold_code(ctx, status: "consumed", user_id: ctx.user.id, expires_at: expires_at)

      late = async_real(fn -> approve(ctx) end)
      await_lock_waiters(1)
      release(holder)

      assert {:error, :not_found_or_expired} = Task.await(late, 20_000)
      assert %{status: "consumed", expires_at: ^expires_at} = code_row(ctx)
    end

    test "overlapping exchanges give one token family", ctx do
      {:ok, _} = approve(ctx)
      holder = hold_code(ctx, vault_name: "held")
      exchanges = for _ <- 1..2, do: async_real(fn -> exchange(ctx) end)
      await_lock_waiters(2)
      release(holder)

      results = Task.await_many(exchanges, 20_000)
      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert {:error, :expired_or_invalid} in results
      assert [_] = live_families(ctx)
    end

    test "sign-out-everywhere racing an exchange leaves no live token", ctx do
      {:ok, _} = approve(ctx)
      holder = hold_code(ctx, vault_name: "held")
      exchange = async_real(fn -> exchange(ctx) end)
      await_lock_waiters(1)
      sign_out = async_real(fn -> revoke(:logout_everywhere, ctx) end)
      await_lock_waiters(2)
      release(holder)

      Task.await(exchange, 20_000)
      Task.await(sign_out, 20_000)
      assert live_families(ctx) == []
    end

    for field <- [:deleted_at, :suspended_at] do
      # The exchange has read the code and its owner, and waits for the lock.
      test "#{field} set while an exchange waits: no token", ctx do
        {:ok, _} = approve(ctx)

        holder =
          hold(fn ->
            RefreshLeeway.lock_user!(ctx.user.id)

            ctx.user
            |> Ecto.Changeset.change(%{unquote(field) => DateTime.utc_now()})
            |> Repo.update!()
          end)

        exchange = async_real(fn -> exchange(ctx) end)
        await_lock_waiters(1)
        release(holder)

        assert {:error, :expired_or_invalid} = Task.await(exchange, 20_000)
        assert live_families(ctx) == []
        assert %{status: "authorized"} = code_row(ctx)
      end
    end

    # The exchange has read the code, and waits for the lock.
    test "the vault deleted while an exchange waits: no token", ctx do
      {:ok, _} = approve(ctx)

      holder =
        hold(fn ->
          RefreshLeeway.lock_user!(ctx.user.id)

          ctx.vault
          |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second))
          |> Repo.update!(skip_tenant_check: true)
        end)

      exchange = async_real(fn -> exchange(ctx) end)
      await_lock_waiters(1)
      release(holder)

      assert {:error, :expired_or_invalid} = Task.await(exchange, 20_000)
      assert live_families(ctx) == []
      assert %{status: "authorized"} = code_row(ctx)
    end

    test "a vault delete racing an exchange leaves no live token", ctx do
      {:ok, _} = approve(ctx)
      holder = hold_code(ctx, vault_name: "held")
      exchange = async_real(fn -> exchange(ctx) end)
      await_lock_waiters(1)
      delete = async_real(fn -> Engram.Vaults.delete_vault(ctx.user, ctx.vault.id) end)
      await_lock_waiters(2)
      release(holder)

      assert {:ok, _} = Task.await(exchange, 20_000)
      assert {:ok, _} = Task.await(delete, 20_000)
      assert live_families(ctx) == []
    end

    test "an exchange that loses its code queues no email", ctx do
      ServiceConfig.put_override(:new_access_email, true)
      ref = :telemetry_test.attach_event_handlers(self(), [[:oban, :engine, :insert_job, :start]])

      {:ok, _} = approve(ctx)
      holder = hold_code(ctx, status: "consumed")
      exchange = async_real(fn -> exchange(ctx) end)
      await_lock_waiters(1)
      release(holder)

      assert {:error, :expired_or_invalid} = Task.await(exchange, 20_000)
      assert live_families(ctx) == []
      # Not even tried: the rollback would also undo a job queued inside it.
      refute_received {_, ^ref, _, _}
    end

    # The token cannot be stored: its owner's row is locked past the timeout.
    test "a failed token write leaves the code usable", ctx do
      {:ok, _} = approve(ctx)

      holder =
        hold(fn ->
          Repo.query!("SELECT id FROM users WHERE id = $1 FOR UPDATE", [
            Ecto.UUID.dump!(ctx.user.id)
          ])
        end)

      Repo.query!("SET lock_timeout = '200ms'")

      try do
        assert_raise Postgrex.Error, ~r/lock_not_available/, fn -> exchange(ctx) end
      after
        Repo.query!("RESET lock_timeout")
        release(holder)
      end

      assert %{status: "authorized"} = code_row(ctx)
      assert {:ok, _} = exchange(ctx)
      assert [_] = live_families(ctx)
    end
  end

  defp other_user do
    user = insert(:user)
    on_exit(fn -> cleanup(user.id) end)
    %{user: user, vault: insert(:vault, user: user)}
  end
end
