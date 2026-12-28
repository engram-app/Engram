defmodule Engram.PasswordResetTest do
  use Engram.DataCase, async: false
  alias Engram.Accounts.PasswordReset
  alias Engram.Auth.DeviceFlow

  defp seeded_member do
    {:ok, _} =
      Engram.Accounts.create_user_with_password(
        "admin#{System.unique_integer([:positive])}@x.com",
        "longpassword1"
      )

    {:ok, u} =
      Engram.Accounts.create_user_with_password(
        "u#{System.unique_integer([:positive])}@x.com",
        "oldpassword1"
      )

    u
  end

  test "issue/2 returns a raw token, stores a hash" do
    user = seeded_member()
    admin = insert(:user, role: "admin")
    {:ok, {raw, tok}} = PasswordReset.issue(user, admin)
    assert is_binary(raw)
    assert tok.token_hash == :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
    assert is_nil(tok.used_at)
  end

  test "redeem/2 sets a new password and consumes the token" do
    user = seeded_member()
    admin = insert(:user, role: "admin")
    {:ok, {raw, _}} = PasswordReset.issue(user, admin)
    assert {:ok, _} = PasswordReset.redeem(raw, "newpassword2")
    assert {:error, :invalid} = PasswordReset.redeem(raw, "another3")
    assert {:ok, _} = Engram.Accounts.verify_password(user.email, "newpassword2")
  end

  test "redeem/2 rejects an expired token" do
    user = seeded_member()
    admin = insert(:user, role: "admin")
    {:ok, {raw, _}} = PasswordReset.issue(user, admin)

    Engram.Repo.update_all(Engram.Accounts.PasswordReset.Token,
      set: [expires_at: ~U[2000-01-01 00:00:00Z]]
    )

    assert {:error, :invalid} = PasswordReset.redeem(raw, "newpassword2")
  end

  # Spec §8/§10 — a reset kills all existing sessions.
  test "redeem/2 revokes the user's existing refresh tokens" do
    user = seeded_member()
    admin = insert(:user, role: "admin")
    {:ok, raw_refresh, _} = Engram.Accounts.create_refresh_token(user)
    {:ok, {raw, _}} = PasswordReset.issue(user, admin)
    assert {:ok, _} = PasswordReset.redeem(raw, "newpassword2")
    assert {:error, _} = Engram.Accounts.consume_refresh_token(raw_refresh)
  end

  test "redeem/2 ends an approved device link code nobody collected" do
    user = seeded_member()
    vault = insert(:vault, user: user)
    admin = insert(:user, role: "admin")
    {:ok, code} = DeviceFlow.start_device_flow("client_1")
    {:ok, _} = DeviceFlow.authorize_device(code.user_code, user, vault.id)
    {:ok, {raw, _}} = PasswordReset.issue(user, admin)
    assert {:ok, _} = PasswordReset.redeem(raw, "newpassword2")
    assert {:error, :expired_or_invalid} = DeviceFlow.exchange_device_code(code.device_code)
  end

  # The revoke's cache evictions and socket kick must wait for the reset's
  # own commit: fired from inside it, a request or reconnect in between
  # re-reads the device family as live and re-caches it.
  test "redeem/2 runs the revoke's after-commit work once the reset commits" do
    user = seeded_member()
    admin = insert(:user, role: "admin")
    {:ok, {raw, _}} = PasswordReset.issue(user, admin)
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(id, [:engram, :repo, :query], &__MODULE__.revoke_hook/4, {self(), id})

    on_exit(fn -> :telemetry.detach(id) end)

    assert {:ok, _} = PasswordReset.redeem(raw, "newpassword2")
    assert_received {:after_commit_ran, in_transaction?}
    refute in_transaction?
  end

  @doc false
  def revoke_hook(_event, _measurements, %{source: "device_refresh_tokens"}, {pid, id}) do
    :telemetry.detach(id)

    Engram.Repo.after_commit(fn ->
      send(pid, {:after_commit_ran, Engram.Repo.in_transaction?()})
    end)
  end

  def revoke_hook(_event, _measurements, _metadata, _config), do: :ok
end
