defmodule Engram.Crypto.RotationLockTest do
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Crypto.RotationLock
  alias Engram.Repo

  setup do
    {:ok, user: insert(:user)}
  end

  defp row(user), do: Repo.get!(User, user.id, skip_tenant_check: true)

  defp lock_without_key!(user, ago_seconds) do
    at = DateTime.add(DateTime.utc_now(), -ago_seconds, :second)

    Repo.update_all(
      from(u in User, where: u.id == ^user.id),
      [set: [dek_rotation_locked_at: at]],
      skip_tenant_check: true
    )

    at
  end

  test "acquire/2 locks the user and saves the key", %{user: user} do
    assert {:ok, %{slice: 1, user: locked}} = RotationLock.acquire(user.id, "sealed")
    assert %{encrypted_dek_pending: "sealed"} = fresh = row(user)
    assert locked.dek_rotation_locked_at == fresh.dek_rotation_locked_at
    assert RotationLock.locked?(user.id)
  end

  # The previous release takes over a lock older than 10 minutes, and would
  # replace the saved key.
  test "the lock never looks stale to the previous release", %{user: user} do
    {:ok, _} = RotationLock.acquire(user.id, "sealed")
    assert DateTime.diff(DateTime.utc_now(), row(user).dek_rotation_locked_at, :second) < 0
  end

  test "acquire/2 refuses while a run is live, resumes a paused one", %{user: user} do
    {:ok, %{slice: 1}} = RotationLock.acquire(user.id, "sealed")
    assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, "other")

    :ok = RotationLock.pause(user.id, 1)
    assert {:ok, %{slice: 2, user: resumed}} = RotationLock.acquire(user.id, "other")
    assert resumed.encrypted_dek_pending == "sealed"
  end

  test "a run taken over can neither pause nor finish", %{user: user} do
    {:ok, %{slice: 1}} = RotationLock.acquire(user.id, "sealed")
    :ok = RotationLock.pause(user.id, 1)
    {:ok, %{slice: 2}} = RotationLock.acquire(user.id, nil)

    :ok = RotationLock.pause(user.id, 1)
    assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, nil)

    assert {:error, :rotation_taken_over} =
             RotationLock.finish(user.id, 1, 2, fn -> flunk("ran for a run taken over") end)

    assert row(user).encrypted_dek_pending == "sealed"
  end

  test "finish/4 makes the saved key current and unlocks", %{user: user} do
    {:ok, %{slice: slice}} = RotationLock.acquire(user.id, "sealed")
    assert {:ok, :done} = RotationLock.finish(user.id, slice, 7, fn -> :done end)

    assert %{encrypted_dek: "sealed", encrypted_dek_pending: nil, dek_version: 7} = row(user)
    refute RotationLock.locked?(user.id)
  end

  test "finish/4 reports a user deleted meanwhile", %{user: user} do
    {:ok, %{slice: slice}} = RotationLock.acquire(user.id, "sealed")
    Repo.delete_all(from(u in User, where: u.id == ^user.id), skip_tenant_check: true)

    id = user.id

    assert {:error, {:user_vanished_mid_rotation, ^id}} =
             RotationLock.finish(id, slice, 2, fn -> :done end)
  end

  test "acquire/2 on a user that does not exist" do
    assert {:error, :not_found} = RotationLock.acquire(Ecto.UUID.generate(), "sealed")
  end

  test "no saved key and none given starts nothing", %{user: user} do
    assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, nil)
    refute RotationLock.locked?(user.id)
  end

  describe "a lock without a saved key (an older release's run)" do
    test "a recent one may still be running", %{user: user} do
      at = lock_without_key!(user, 9 * 60)
      assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, "sealed")
      assert row(user).dek_rotation_locked_at == at
    end

    test "an old one is never taken over", %{user: user} do
      at = lock_without_key!(user, 11 * 60)
      assert {:error, :half_state_pending} = RotationLock.acquire(user.id, "sealed")
      assert %{dek_rotation_locked_at: ^at, encrypted_dek_pending: nil} = row(user)
    end
  end
end
