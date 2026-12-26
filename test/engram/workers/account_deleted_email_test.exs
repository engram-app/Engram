defmodule Engram.Workers.AccountDeletedEmailTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.Accounts.Lifecycle
  alias Engram.Accounts.User
  alias Engram.Email.SendRate
  alias Engram.Workers.AccountDeletedEmail

  setup :verify_on_exit!

  setup do
    prev_provider = Application.get_env(:engram, :email_provider)
    prev_rate = Application.get_env(:engram, :email_send_rate)
    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)

    on_exit(fn ->
      restore(:email_provider, prev_provider)
      restore(:email_send_rate, prev_rate)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:engram, key)
  defp restore(key, value), do: Application.put_env(:engram, key, value)

  # One send, already taken. Windows start at multiples of their length on the
  # wall clock, so a 10-minute one could roll over mid-test. This one rolls over
  # in 2033.
  defp fill_pacer do
    Application.put_env(:engram, :email_send_rate,
      limit: 1,
      scale_ms: 1_000_000_000_000,
      max_wait_ms: 0
    )

    _ = SendRate.await()
    assert {:error, {:rate_limited, nil}} = SendRate.await()
  end

  test "a full pacer snoozes the notice, and a later run sends it once the account row is gone" do
    fill_pacer()
    user = insert(:user, email: "leaving@example.com", external_id: nil)

    assert :ok = Lifecycle.delete_account(user, :user)
    refute Repo.get(User, user.id, skip_tenant_check: true)

    assert [job] = all_enqueued(worker: AccountDeletedEmail)
    assert {:snooze, _} = perform_job(AccountDeletedEmail, job.args)

    Application.put_env(:engram, :email_send_rate, limit: 1_000_000)
    test_pid = self()

    expect(Engram.Email.ProviderMock, :send, fn to, subject, _html, opts ->
      send(test_pid, {:sent, to, subject, opts[:idempotency_key]})
      :ok
    end)

    assert :ok = perform_job(AccountDeletedEmail, job.args)
    assert_received {:sent, "leaving@example.com", "Your Engram account has been deleted", key}
    assert key =~ user.id
  end

  test "two deletes racing on one account queue one notice" do
    # Both callers loaded the user before either marked it.
    user = insert(:user, external_id: nil)

    assert :ok = Lifecycle.soft_delete(user, :user)
    first = Repo.reload!(user, skip_tenant_check: true).deleted_at
    assert :ok = Lifecycle.soft_delete(user, :inactivity)

    assert [%{args: %{"reason" => "user"}}] = all_enqueued(worker: AccountDeletedEmail)
    assert Repo.reload!(user, skip_tenant_check: true).deleted_at == first
  end

  test "a delete that loses to a finished one succeeds and queues nothing more" do
    user = insert(:user, external_id: nil)

    assert :ok = Lifecycle.delete_account(user, :user)
    assert :ok = Lifecycle.delete_account(user, :clerk)

    assert [_one] = all_enqueued(worker: AccountDeletedEmail)
  end

  test "the queued job holds no readable address" do
    user = insert(:user, email: "private@example.com")

    assert :ok = Lifecycle.soft_delete(user, :user)

    assert [job] = all_enqueued(worker: AccountDeletedEmail)
    refute inspect(job.args) =~ "private@example.com"
  end

  test "a job whose address cannot be opened is cancelled, not retried forever" do
    args = %{"recipient" => "garbage", "reason" => "user", "idempotency_key" => "k"}

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:cancel, :unreadable_recipient} = perform_job(AccountDeletedEmail, args)
    end)
  end
end
