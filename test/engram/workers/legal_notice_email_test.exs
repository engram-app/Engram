defmodule Engram.Workers.LegalNoticeEmailTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.Email.Suppression
  alias Engram.LegalFixtures
  alias Engram.Onboarding
  alias Engram.Workers.LegalNoticeEmail

  setup :verify_on_exit!

  setup do
    prev_provider = Application.get_env(:engram, :email_provider)
    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)

    on_exit(fn ->
      if is_nil(prev_provider),
        do: Application.delete_env(:engram, :email_provider),
        else: Application.put_env(:engram, :email_provider, prev_provider)

      LegalFixtures.reset_version_cache()
    end)

    LegalFixtures.insert_version(version: "2026-05-19")
    LegalFixtures.insert_version(document: "privacy_policy", version: "2026-05-19")

    LegalFixtures.insert_version(
      document: "privacy_policy",
      version: "2026-10-12",
      material: false,
      effective_date: ~D[2099-11-11],
      changelog: "Analytics <now> linked to your account."
    )

    LegalFixtures.reset_version_cache()
    %{user: insert(:user, email: "u@example.com")}
  end

  defp args(user, kind \\ "notice"),
    do: %{
      "user_id" => user.id,
      "document" => "privacy_policy",
      "version" => "2026-10-12",
      "kind" => kind
    }

  test "emails the change, its effective date and the policy link", %{user: user} do
    expect(Engram.Email.ProviderMock, :send, fn to, subject, html, _opts ->
      assert to == "u@example.com"
      assert subject == "Engram Privacy Policy Update"
      assert html =~ "November 11, 2099"
      assert html =~ "Analytics &lt;now&gt; linked to your account."
      assert html =~ "https://engram.page/privacy"
      assert html =~ "You do not need to do anything."
      refute html =~ "Review and accept"
      :ok
    end)

    assert :ok = perform_job(LegalNoticeEmail, args(user))
  end

  test "a reminder says so in the subject", %{user: user} do
    expect(Engram.Email.ProviderMock, :send, fn _to, subject, _html, _opts ->
      assert subject == "Engram Privacy Policy Reminder"
      :ok
    end)

    assert :ok = perform_job(LegalNoticeEmail, args(user, "reminder"))
  end

  test "a material change asks the user to accept it", %{user: user} do
    LegalFixtures.insert_version(
      version: "2026-10-12",
      material: true,
      effective_date: ~D[2099-11-11]
    )

    expect(Engram.Email.ProviderMock, :send, fn _to, subject, html, _opts ->
      assert subject == "Engram Terms of Service Update"
      assert html =~ "Review and accept"
      assert html =~ "https://app.engram.page/onboard/agreement"
      :ok
    end)

    args = %{args(user) | "document" => "terms_of_service"}
    assert :ok = perform_job(LegalNoticeEmail, args)
  end

  test "skips a user who already accepted the version", %{user: user} do
    {:ok, _} = Onboarding.accept_terms(user, "2026-05-19", "h", "2026-10-12", "h", %{})
    expect(Engram.Email.ProviderMock, :send, 0, fn _, _, _, _ -> :ok end)
    assert :ok = perform_job(LegalNoticeEmail, args(user))
  end

  test "skips a deleted user" do
    user = insert(:user, deleted_at: DateTime.utc_now())
    expect(Engram.Email.ProviderMock, :send, 0, fn _, _, _, _ -> :ok end)
    assert :ok = perform_job(LegalNoticeEmail, args(user))
  end

  test "a suppressed address is not retried", %{user: user} do
    {:ok, _} = Suppression.suppress("u@example.com", :bounced)
    expect(Engram.Email.ProviderMock, :send, 0, fn _, _, _, _ -> :ok end)
    assert :ok = perform_job(LegalNoticeEmail, args(user))
  end

  test "a provider failure is returned so Oban retries", %{user: user} do
    expect(Engram.Email.ProviderMock, :send, fn _, _, _, _ -> {:error, :rate_limited} end)
    assert {:error, :rate_limited} = perform_job(LegalNoticeEmail, args(user))
  end

  # 2026-12-09: 2082 notices hit Resend 429 and burned their 10 attempts in
  # about 20 minutes. A 429 is backpressure: snooze, which spends no attempt.
  describe "Resend 429" do
    test "a rate limit snoozes for Retry-After", %{user: user} do
      expect(Engram.Email.ProviderMock, :send, fn _, _, _, _ ->
        {:error, {:rate_limited, 7}}
      end)

      assert {:snooze, 7} = perform_job(LegalNoticeEmail, args(user))
    end

    test "a rate limit with no hint snoozes a short, jittered while", %{user: user} do
      stub(Engram.Email.ProviderMock, :send, fn _, _, _, _ -> {:error, {:rate_limited, nil}} end)

      for _ <- 1..20 do
        assert {:snooze, s} = perform_job(LegalNoticeEmail, args(user))
        assert s in 30..60
      end
    end

    # oban-scheduling-model rule 5: a job that keeps meeting a shut gate backs
    # off by its `meta["snoozed"]`, never a fixed interval.
    test "a repeated rate limit with no hint backs off", %{user: user} do
      stub(Engram.Email.ProviderMock, :send, fn _, _, _, _ -> {:error, {:rate_limited, nil}} end)

      assert {:snooze, s} = perform_job(LegalNoticeEmail, args(user), meta: %{"snoozed" => 4})
      assert s in 480..960
      assert {:snooze, s} = perform_job(LegalNoticeEmail, args(user), meta: %{"snoozed" => 40})
      assert s in 1800..3600
    end

    test "a repeated short Retry-After backs off too", %{user: user} do
      stub(Engram.Email.ProviderMock, :send, fn _, _, _, _ -> {:error, {:rate_limited, 1}} end)
      assert {:snooze, 32} = perform_job(LegalNoticeEmail, args(user), meta: %{"snoozed" => 5})
    end

    test "a huge Retry-After is capped at an hour", %{user: user} do
      expect(Engram.Email.ProviderMock, :send, fn _, _, _, _ ->
        {:error, {:rate_limited, 10_000_000_000}}
      end)

      assert {:snooze, 3600} = perform_job(LegalNoticeEmail, args(user))
    end

    test "a zero Retry-After still snoozes at least a second", %{user: user} do
      expect(Engram.Email.ProviderMock, :send, fn _, _, _, _ -> {:error, {:rate_limited, 0}} end)
      assert {:snooze, 1} = perform_job(LegalNoticeEmail, args(user))
    end

    test "a daily quota snoozes past the next UTC midnight and says so", %{user: user} do
      expect(Engram.Email.ProviderMock, :send, fn _, _, _, _ ->
        {:error, {:quota_exceeded, :daily}}
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:snooze, s} = perform_job(LegalNoticeEmail, args(user))
          send(self(), {:snooze, s})
        end)

      assert_received {:snooze, s}
      now = DateTime.utc_now()
      midnight = DateTime.new!(Date.add(DateTime.to_date(now), 1), ~T[00:00:00], "Etc/UTC")
      until = DateTime.diff(midnight, now)
      assert s >= until and s <= until + 900
      assert log =~ "Email held: Resend daily quota exceeded"
      refute log =~ "u@example.com"
    end

    test "a monthly quota snoozes past the first of next month", %{user: user} do
      expect(Engram.Email.ProviderMock, :send, fn _, _, _, _ ->
        {:error, {:quota_exceeded, :monthly}}
      end)

      assert {:snooze, s} = perform_job(LegalNoticeEmail, args(user))
      now = DateTime.utc_now()
      first = now |> DateTime.to_date() |> Date.end_of_month() |> Date.add(1)
      until = DateTime.diff(DateTime.new!(first, ~T[00:00:00], "Etc/UTC"), now)
      assert s >= until and s <= until + 900
    end
  end
end
