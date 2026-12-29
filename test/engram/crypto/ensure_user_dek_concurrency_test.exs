defmodule Engram.Crypto.EnsureUserDekConcurrencyTest do
  @moduledoc """
  Two first writes that both create the user's DEK. The wrap runs outside any
  transaction, so both can hold a fresh DEK at once: only the one that is
  stored may ever be used, or its ciphertext is unreadable for good.

  Two real sessions: everything is committed through `unboxed_run` and deleted
  afterwards.
  """
  # async: false because the test swaps the global :key_provider.
  use ExUnit.Case, async: false

  import Engram.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Crypto.DekCache
  alias Engram.Repo

  setup do
    Mox.set_mox_global()
    original = Application.get_env(:engram, :key_provider)
    Application.put_env(:engram, :key_provider, Engram.Crypto.KeyProvider.AwsKms)

    user = Sandbox.unboxed_run(Repo, fn -> insert(:user) end)

    on_exit(fn ->
      Application.put_env(:engram, :key_provider, original)
      DekCache.invalidate(user.id)

      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("DELETE FROM users WHERE id = $1", [Ecto.UUID.dump!(user.id)])
      end)
    end)

    test_pid = self()

    # Each wrap reports itself and its DEK, then waits to be let go.
    Mox.stub(Engram.AwsKmsMock, :encrypt, fn dek, _context ->
      send(test_pid, {:wrapping, self(), dek})

      receive do
        :store -> {:ok, "wrapped" <> dek}
        :fail -> {:error, :network_error}
      after
        10_000 -> {:error, :network_error}
      end
    end)

    Mox.stub(Engram.AwsKmsMock, :decrypt, fn "wrapped" <> dek, _context -> {:ok, dek} end)
    %{user: user}
  end

  # What a first write does: create the DEK, then load it to encrypt with.
  defp first_write(user) do
    Task.async(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        with {:ok, user} <- Crypto.ensure_user_dek(user),
             {:ok, dek} <- Crypto.get_dek(user),
             do: {:ok, user.encrypted_dek, dek}
      end)
    end)
  end

  defp stored(user) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.get!(User, user.id, skip_tenant_check: true).encrypted_dek
    end)
  end

  defp wrapping(%Task{pid: pid}) do
    assert_receive {:wrapping, ^pid, dek}, 5_000
    dek
  end

  test "the first wrap stored wins, and the loser uses it", %{user: user} do
    a = first_write(user)
    b = first_write(user)

    # Both hold a DEK of their own, and neither holds the user row.
    dek_a = wrapping(a)
    dek_b = wrapping(b)
    assert dek_a != dek_b

    send(b.pid, :store)
    assert {:ok, blob, ^dek_b} = Task.await(b)

    send(a.pid, :store)
    assert {:ok, ^blob, ^dek_b} = Task.await(a)

    assert stored(user) == blob
    assert {:ok, ^dek_b} = DekCache.get(user.id)

    # Cold, as on any other node: the stored blob opens to the same DEK.
    DekCache.invalidate(user.id)
    assert {:ok, ^blob, ^dek_b} = Task.await(first_write(user))
    refute_received {:wrapping, _, _}
  end

  test "wraps let go at the same moment store one DEK", %{user: user} do
    writes = for _ <- 1..8, do: first_write(user)
    deks = Enum.map(writes, &wrapping/1)
    assert length(Enum.uniq(deks)) == 8

    Enum.each(writes, &send(&1.pid, :store))
    assert [{:ok, blob, dek}] = writes |> Task.await_many() |> Enum.uniq()

    assert blob == stored(user)
    assert dek in deks
    assert {:ok, ^dek} = DekCache.get(user.id)
  end

  test "a wrap that fails after another was stored uses the stored one", %{user: user} do
    a = first_write(user)
    b = first_write(user)
    wrapping(a)
    dek_b = wrapping(b)

    send(b.pid, :store)
    assert {:ok, blob, ^dek_b} = Task.await(b)

    send(a.pid, :fail)
    assert {:ok, ^blob, ^dek_b} = Task.await(a)
  end
end
