defmodule Engram.Crypto.RotationWriteGateTest do
  @moduledoc """
  A write under `RotationGate.gated/1` and a key rotation keep each other out
  (#3198): the write holds the user's shared advisory lock until it commits,
  and the rotation starts only once it holds that lock alone.

  The other side of each race is a second, real connection: the sandbox's own
  is one session, which never conflicts with itself.
  """
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Crypto.{DekCache, RotationGate, RotationInProgressError, RotationLock}
  alias Engram.Notes.{CrdtBridge, CrdtPersistence, CrdtUpdateLog}
  alias Engram.Repo

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture(dek_version: 1)

    {:ok, other} =
      Postgrex.start_link(
        Keyword.take(Repo.config(), ~w(hostname port username password database socket_dir)a)
      )

    {:ok, user: user, other: other}
  end

  defp key(user), do: RotationGate.write_lock_id(user.id)

  # Runs `fun` while the second connection holds the user's lock.
  defp while_held(other, user, lock, fun) do
    {:ok, result} =
      Postgrex.transaction(other, fn conn ->
        Postgrex.query!(conn, "SELECT #{lock}(hashtextextended($1, 0))", [key(user)])
        fun.()
      end)

    result
  end

  defp seal(user) do
    {:ok, sealed, _dek} =
      Crypto.KeyProvider.Local.rotate_dek(user.encrypted_dek, %{user_id: user.id})

    sealed
  end

  defp set!(user, changes),
    do:
      Repo.update_all(from(u in User, where: u.id == ^user.id), [set: changes],
        skip_tenant_check: true
      )

  defp gated_write(user),
    do: RotationGate.gated(fn -> Repo.with_tenant!(user.id, fn -> :written end) end)

  test "a rotation waits for a running write, then gives up without a trace", ctx do
    %{user: user, other: other} = ctx
    Application.put_env(:engram, :dek_rotation_write_wait_ms, 100)
    on_exit(fn -> Application.delete_env(:engram, :dek_rotation_write_wait_ms) end)
    sealed = seal(user)

    while_held(other, user, "pg_advisory_xact_lock_shared", fn ->
      assert {:error, :writes_running} = RotationLock.acquire(user.id, sealed)
    end)

    row = Repo.get!(User, user.id, skip_tenant_check: true)
    assert row.dek_rotation_locked_at == nil
    assert row.encrypted_dek_pending == nil

    # The write is done.
    assert {:ok, %{slice: 1}} = RotationLock.acquire(user.id, sealed)
  end

  test "a gated write holds the lock to the end of its transaction", ctx do
    %{user: user, other: other} = ctx

    free? = fn ->
      Postgrex.query!(other, "SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))", [
        key(user)
      ]).rows
    end

    assert [[true]] = free?.()

    RotationGate.gated(fn ->
      Repo.with_tenant!(user.id, fn -> assert [[false]] = free?.() end)
    end)
  end

  test "a write is refused while a rotation takes the lock", %{user: user, other: other} do
    while_held(other, user, "pg_advisory_xact_lock", fn ->
      assert_raise RotationInProgressError, fn -> gated_write(user) end
    end)

    assert :written = gated_write(user)
  end

  test "a write is refused while the user is locked, nested or not", %{user: user} do
    set!(user, dek_rotation_locked_at: DateTime.utc_now())
    assert_raise RotationInProgressError, fn -> gated_write(user) end

    assert_raise RotationInProgressError, fn ->
      Repo.with_tenant!(user.id, fn -> RotationGate.gated(fn -> :written end) end)
    end
  end

  describe "a key loaded before a whole rotation" do
    # Started and finished in between: no lock is left to see.
    defp whole_rotation!(user), do: set!(user, dek_generation: user.dek_generation + 2)

    test "is refused at the write, and the next attempt loads the key again", %{user: user} do
      assert_raise RotationInProgressError, fn ->
        RotationGate.gated(fn ->
          {:ok, _dek} = Crypto.get_dek(user)
          whole_rotation!(user)
          Repo.with_tenant!(user.id, fn -> :written end)
        end)
      end

      assert DekCache.get(user.id) == :miss

      assert :written =
               RotationGate.gated(fn ->
                 {:ok, _dek} = Crypto.get_dek(user)
                 Repo.with_tenant!(user.id, fn -> :written end)
               end)
    end

    test "is refused inside the transaction, when the cache is stale", %{user: user} do
      {:ok, _dek} = Crypto.get_dek(user)
      whole_rotation!(user)

      assert_raise RotationInProgressError, fn ->
        RotationGate.gated(fn ->
          Repo.with_tenant!(user.id, fn -> Crypto.get_dek(user) end)
        end)
      end
    end

    test "is refused when a second load in the unit gets the new key", %{user: user} do
      assert_raise RotationInProgressError, fn ->
        RotationGate.gated(fn ->
          {:ok, _dek} = Crypto.get_dek(user)
          whole_rotation!(user)
          DekCache.invalidate(user.id)
          Crypto.get_dek(user)
        end)
      end
    end

    test "is forgotten when the unit of work ends", %{user: user} do
      RotationGate.gated(fn -> {:ok, _dek} = Crypto.get_dek(user) end)
      whole_rotation!(user)
      assert :written = gated_write(user)
    end
  end

  test "a live edit is not saved while the user is locked", %{user: user} do
    vault = Engram.Fixtures.insert_vault!(user, "Live")
    note = Engram.Fixtures.insert_note!(user, vault, %{path: "a.md", content: "base"})
    {:ok, %{state: update}} = CrdtBridge.merge_plaintext(nil, "typed")
    state = %{user_id: user.id, vault_id: vault.id, note_id: note.id}

    rows = fn ->
      Repo.with_tenant!(user.id, fn ->
        Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count)
      end)
    end

    # Its key is cached already, as in a room that has been typing.
    {:ok, _dek} = Crypto.get_dek(user)
    set!(user, dek_rotation_locked_at: DateTime.utc_now())
    failures = CrdtPersistence.append_failures()

    _ = CrdtPersistence.update_v1(state, update, note.id, CrdtBridge.new_doc())
    assert rows.() == 0
    # What keeps the client from being acknowledged.
    assert CrdtPersistence.append_failures() == failures + 1

    set!(user, dek_rotation_locked_at: nil)
    _ = CrdtPersistence.update_v1(state, update, note.id, CrdtBridge.new_doc())
    assert rows.() == 1
  end
end
