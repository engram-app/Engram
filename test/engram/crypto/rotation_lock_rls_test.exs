defmodule Engram.Crypto.RotationLockRlsTest do
  @moduledoc """
  `RotationLock` under an ENFORCED row-level security policy.

  It reads two tables that carry `FORCE ROW LEVEL SECURITY`: `attachments`
  (pending verifies defer a rotation) and `dek_rotation_progress` (which run
  holds the rotation). An unscoped read of either is filtered to no row, with
  no error: the first would let a rotation brand correct files failed, the
  second would lose the run. The suite connects as a superuser, which bypasses
  RLS even under FORCE, so `rotation_lock_test.exs` cannot see that
  (`docs/context/rls-enforcement-testing-traps.md`).
  """
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.RlsCase

  alias Engram.Attachments.Attachment
  alias Engram.Crypto.{RotationLock, RotationProgress}
  alias Engram.Repo

  setup do
    {:ok, user: insert(:user)}
  end

  describe "a pending verify" do
    setup %{user: user} do
      vault = Engram.Fixtures.insert_vault!(user, "v")
      att = Engram.Fixtures.insert_attachment!(user, vault, %{path: "pending.bin"})

      Repo.update_all(
        from(a in Attachment, where: a.id == ^att.id),
        [set: [verified: nil, storage_key: "k"]],
        skip_tenant_check: true
      )

      :ok
    end

    # CONTROL: without it a green file cannot tell a scoped guard from a role
    # drop that never engaged.
    test "control: the dropped role cannot see it unscoped", %{user: user} do
      assert {:returned, 0} =
               as_prod_role(fn ->
                 Repo.one(
                   from(a in Attachment, where: a.user_id == ^user.id, select: count(a.id)),
                   skip_tenant_check: true
                 )
               end)
    end

    test "defers the rotation", %{user: user} do
      assert {:returned, {:error, :verify_pending}} =
               as_prod_role(fn -> RotationLock.acquire(user.id, "sealed") end)
    end
  end

  describe "the progress row" do
    test "control: the dropped role cannot see it unscoped", %{user: user} do
      {:ok, _} = RotationLock.acquire(user.id, "sealed")

      assert {:returned, 0} =
               as_prod_role(fn ->
                 Repo.one(from(p in RotationProgress, select: count(p.user_id)),
                   skip_tenant_check: true
                 )
               end)
    end

    test "start, pause, resume and finish all find it", %{user: user} do
      assert {:returned, {:ok, :done}} =
               as_prod_role(fn ->
                 {:ok, %{slice: 1}} = RotationLock.acquire(user.id, "sealed")
                 :ok = RotationLock.pause(user.id, 1)
                 {:ok, %{slice: 2}} = RotationLock.acquire(user.id, nil)
                 RotationLock.finish(user.id, 2, 2, fn -> :done end)
               end)
    end
  end
end
