defmodule Engram.Crypto.DekRotationResumeTest do
  @moduledoc """
  A rotation that stops can be run again (#3198): the new key is saved before
  the first row is converted, and the rerun uses it instead of making another.
  """
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Crypto.{RotationLock, UserDekRotation}
  alias Engram.Notes
  alias Engram.Repo

  setup do
    Engram.ServiceConfig.put_override(:legacy_filter_fields, false)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture(dek_version: 1)
    vault = Engram.Fixtures.insert_vault!(user, "Resume")

    {:ok, _note} =
      Notes.upsert_note(
        user,
        vault,
        %{"path" => "Folder/Kept.md", "content" => "# Kept\n\nstill readable"},
        actor: "api"
      )

    {:ok, user: user, vault: vault}
  end

  defp row(user), do: Repo.get!(User, user.id, skip_tenant_check: true)

  defp progress(user) do
    Repo.with_tenant!(user.id, fn ->
      %{rows: rows} =
        Repo.query!(
          "SELECT slice, heartbeat_at FROM dek_rotation_progress WHERE user_id = $1",
          [Ecto.UUID.dump!(user.id)]
        )

      rows
    end)
  end

  defp set_heartbeat!(user, ago_seconds) do
    at = DateTime.add(DateTime.utc_now(), -ago_seconds, :second)

    Repo.with_tenant!(user.id, fn ->
      %{num_rows: 1} =
        Repo.query!(
          "UPDATE dek_rotation_progress SET heartbeat_at = $2 WHERE user_id = $1",
          [Ecto.UUID.dump!(user.id), at]
        )
    end)
  end

  defp start!(user) do
    {:ok, sealed, dek} =
      Crypto.KeyProvider.Local.rotate_dek(user.encrypted_dek, %{user_id: user.id})

    {:ok, run} = RotationLock.acquire(user.id, sealed)
    {run, sealed, dek}
  end

  defp assert_finished_and_readable(user, vault) do
    fresh = row(user)
    assert fresh.dek_rotation_locked_at == nil
    assert fresh.encrypted_dek_pending == nil
    assert fresh.dek_version == user.dek_version + 1
    assert fresh.encrypted_dek != user.encrypted_dek
    assert progress(user) == []

    assert {:ok, %{content: "# Kept\n\nstill readable"}} =
             Notes.get_note(fresh, vault, "Folder/Kept.md")
  end

  describe "stopped after the start" do
    test "the rerun finishes under the saved key", %{user: user, vault: vault} do
      {_run, sealed, dek} = start!(user)
      set_heartbeat!(user, 11 * 60)

      assert :ok = UserDekRotation.rotate_user(user.id)

      assert_finished_and_readable(user, vault)
      assert row(user).encrypted_dek == sealed
      assert {:ok, ^dek} = Crypto.get_dek(row(user))
    end

    test "a live run is not taken over, a silent one is", %{user: user} do
      {%{slice: 1}, _sealed, _dek} = start!(user)
      assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, "other key")

      set_heartbeat!(user, 9 * 60)
      assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, "other key")

      set_heartbeat!(user, 11 * 60)
      saved = row(user).encrypted_dek_pending
      assert {:ok, %{slice: 2, user: resumed}} = RotationLock.acquire(user.id, "other key")
      assert resumed.encrypted_dek_pending == saved
      assert row(user).encrypted_dek_pending == saved
    end
  end

  describe "stopped halfway through the sweeps" do
    # `vaults` is swept after folders and notes, so those are under the new
    # key when it fails.
    setup do
      Repo.query!("""
      CREATE FUNCTION stop_rotation() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN RAISE EXCEPTION 'stopped by the test'; END $$
      """)

      Repo.query!(
        "CREATE TRIGGER stop_rotation BEFORE UPDATE ON vaults " <>
          "FOR EACH ROW EXECUTE FUNCTION stop_rotation()"
      )

      :ok
    end

    test "the rerun reads the converted rows and finishes", %{user: user, vault: vault} do
      assert_raise Postgrex.Error, ~r/stopped by the test/, fn ->
        UserDekRotation.rotate_user(user.id)
      end

      stopped = row(user)
      assert stopped.dek_rotation_locked_at
      assert stopped.encrypted_dek == user.encrypted_dek

      Repo.query!("DROP TRIGGER stop_rotation ON vaults")
      # At once: a run that reported its own failure is known to be over.
      assert :ok = UserDekRotation.rotate_user(user.id)

      assert_finished_and_readable(user, vault)
      assert row(user).encrypted_dek == stopped.encrypted_dek_pending
    end
  end

  describe "a lock without a saved key (an older release's run)" do
    test "is never taken over, however old", %{user: user} do
      stale = DateTime.add(DateTime.utc_now(), -24 * 3600, :second)

      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [dek_rotation_locked_at: stale]],
        skip_tenant_check: true
      )

      assert {:error, :half_state_pending} = UserDekRotation.rotate_user(user.id)
      assert %{encrypted_dek_pending: nil, dek_rotation_locked_at: ^stale} = row(user)
    end
  end

  test "the database refuses a saved key on an unlocked user", %{user: user} do
    assert_raise Postgrex.Error, ~r/users_dek_pending_locked/, fn ->
      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [encrypted_dek_pending: "x"]],
        skip_tenant_check: true
      )
    end
  end

  test "the key generation moves at the start and at the flip", %{user: user} do
    before = row(user).dek_generation
    start!(user)
    assert row(user).dek_generation == before + 1
    set_heartbeat!(user, 11 * 60)
    assert :ok = UserDekRotation.rotate_user(user.id)
    assert row(user).dek_generation == before + 2
  end
end
