defmodule Engram.Crypto.DekRotationGuardTest do
  # An interrupted DEK rotation loses the new key (#3198), so every way in
  # refuses unless `DEK_ROTATION_ENABLED` is `true`. The suite switches it on
  # (config/test.exs); these tests switch it off.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import ExUnit.CaptureIO

  alias Engram.Accounts.User
  alias Engram.Crypto.UserDekRotation
  alias Engram.Repo
  alias Engram.Workers.RotateUserDek

  @key :dek_rotation_enabled

  setup do
    previous = Application.fetch_env!(:engram, @key)
    on_exit(fn -> Application.put_env(:engram, @key, previous) end)
    Application.delete_env(:engram, @key)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture(dek_version: 1)
    {:ok, user: user, before: key_columns(user.id)}
  end

  defp key_columns(user_id) do
    User
    |> Repo.get!(user_id, skip_tenant_check: true)
    |> Map.take([:encrypted_dek, :dek_version, :dek_rotation_locked_at])
  end

  test "the rpc entry refuses and changes nothing", %{user: user, before: before} do
    assert {:error, :rotation_disabled} = UserDekRotation.rotate_user(user.id)
    assert key_columns(user.id) == before
  end

  test "the worker discards and changes nothing", %{user: user, before: before} do
    assert {:discard, :rotation_disabled} = perform_job(RotateUserDek, %{"user_id" => user.id})
    assert key_columns(user.id) == before
  end

  test "the mix task exits 8 and changes nothing", %{user: user, before: before} do
    message =
      capture_io(:stderr, fn ->
        capture_io(fn ->
          assert {:shutdown, 8} =
                   catch_exit(Mix.Tasks.Engram.RotateUserDek.run(["--user-id", user.id]))
        end)
      end)

    assert message =~ "DEK_ROTATION_ENABLED"
    assert key_columns(user.id) == before
  end

  test "only `true` switches it on", %{user: user, before: before} do
    for value <- [false, nil, "true", 1] do
      Application.put_env(:engram, @key, value)
      assert {:error, :rotation_disabled} = UserDekRotation.rotate_user(user.id)
    end

    assert key_columns(user.id) == before
  end
end
