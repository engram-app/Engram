defmodule Engram.BillingDunningTest do
  # async: false: swaps the global :email_provider app env.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  import Ecto.Query, only: [from: 2]

  alias Engram.Billing
  alias Engram.Workers.PlanEndedEmail

  setup :verify_on_exit!

  setup do
    prev = Application.get_env(:engram, :email_provider)
    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)
    on_exit(fn -> Application.put_env(:engram, :email_provider, prev) end)

    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :billing, :dunning]])
    on_exit(fn -> :telemetry.detach(ref) end)

    user = insert(:user)
    insert(:subscription, user: user, paddle_subscription_id: "sub_dun", tier: "pro")
    %{user: user, ref: ref}
  end

  defp deliver(type, status, minute) do
    Billing.upsert_from_paddle_event(%{
      "event_type" => type,
      "occurred_at" => "2026-11-01T10:#{minute}:00.000000Z",
      "data" => %{
        "id" => "sub_dun",
        "status" => status,
        "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}]
      }
    })
  end

  defp assert_outcome(outcome) do
    assert_received {[:engram, :billing, :dunning], _, %{count: 1}, %{outcome: ^outcome}}
  end

  test "recovery: past_due -> active sends no email", %{user: user} do
    assert {:ok, _} = deliver("subscription.past_due", "past_due", "01")
    assert_outcome(:entered)
    assert {:ok, _} = deliver("subscription.updated", "active", "02")
    assert_outcome(:recovered)
    refute_enqueued(worker: PlanEndedEmail)
    assert Billing.tier(user) == :pro
  end

  test "past_due -> paused emails once, even on duplicate webhooks", %{user: user} do
    deliver("subscription.past_due", "past_due", "01")
    deliver("subscription.updated", "paused", "02")
    assert_outcome(:lapsed)
    deliver("subscription.updated", "paused", "02")
    deliver("subscription.updated", "paused", "03")

    assert [_one] = all_enqueued(worker: PlanEndedEmail)
    assert Billing.tier(user) == :free
    # Dropped to Free, not locked out at the onboarding billing step.
    assert Repo.reload!(user).free_tier_accepted_at

    expect(Engram.Email.ProviderMock, :send, fn to, subject, html, _ ->
      assert to == user.email
      assert subject =~ "Pro"
      assert html =~ "settings/billing"
      {:ok, "id"}
    end)

    assert %{success: 1} = Oban.drain_queue(queue: :events)
  end

  test "a Resend 429 on the lapse email snoozes, spending no attempt" do
    deliver("subscription.past_due", "past_due", "01")
    deliver("subscription.updated", "paused", "02")

    expect(Engram.Email.ProviderMock, :send, fn _, _, _, _ -> {:error, {:rate_limited, 7}} end)
    assert %{snoozed: 1, failure: 0} = Oban.drain_queue(queue: :events)
  end

  test "past_due -> canceled emails once", %{user: _user} do
    deliver("subscription.past_due", "past_due", "01")
    deliver("subscription.canceled", "canceled", "02")
    deliver("subscription.canceled", "canceled", "02")
    assert [_one] = all_enqueued(worker: PlanEndedEmail)
  end

  test "paused then canceled does not email again" do
    deliver("subscription.past_due", "past_due", "01")
    deliver("subscription.updated", "paused", "02")
    deliver("subscription.canceled", "canceled", "03")
    assert [_one] = all_enqueued(worker: PlanEndedEmail)
  end

  test "voluntary cancel from active sends no lapse email" do
    deliver("subscription.canceled", "canceled", "01")
    refute_enqueued(worker: PlanEndedEmail)
    refute_received {[:engram, :billing, :dunning], _, _, _}
  end

  test "past_due -> paused -> resumed -> active", %{user: user} do
    deliver("subscription.past_due", "past_due", "01")
    deliver("subscription.updated", "paused", "02")

    expect(Engram.Paddle.ClientMock, :resume_subscription, fn "sub_dun" ->
      {:ok, %{"id" => "sub_dun", "status" => "active"}}
    end)

    assert {:ok, _} = Engram.Billing.Subscriptions.resume(user)
    deliver("subscription.updated", "active", "03")
    assert Billing.tier(user) == :pro
  end

  # Paddle: a resume whose charge is declined moves the paused subscription to
  # past_due and Retain runs a fresh 30-day recovery. Mirroring that past_due
  # would re-grant the paid tier (past_due is entitled) per declined resume.
  test "a declined resume keeps the row paused: no new grace, no second email", %{user: user} do
    deliver("subscription.past_due", "past_due", "01")
    deliver("subscription.updated", "paused", "02")
    assert_outcome(:lapsed)

    deliver("subscription.past_due", "past_due", "03")
    assert Billing.tier(user) == :free

    assert Repo.reload!(Billing.get_subscription(user), skip_tenant_check: true).status ==
             "paused"

    deliver("subscription.updated", "paused", "04")
    assert [_one] = all_enqueued(worker: PlanEndedEmail)

    # The card is fixed during the new recovery: access comes back.
    deliver("subscription.updated", "active", "05")
    assert Billing.tier(user) == :pro
  end

  test "the lapse email skips a row whose tier has no paid plan", %{user: user} do
    Repo.update_all(
      from(s in Engram.Billing.Subscription, where: s.user_id == ^user.id),
      [set: [status: "paused", tier: "free"]],
      skip_tenant_check: true
    )

    assert :ok = perform_job(PlanEndedEmail, %{user_id: user.id})
  end

  test "resume refuses a subscription that is not paused", %{user: user} do
    assert {:error, :not_paused} = Engram.Billing.Subscriptions.resume(user)
  end

  test "no email if the plan recovered before the job ran", %{user: user} do
    deliver("subscription.past_due", "past_due", "01")
    deliver("subscription.updated", "paused", "02")
    deliver("subscription.updated", "active", "03")
    assert :ok = perform_job(PlanEndedEmail, %{user_id: user.id})
  end

  test "the past_due gauge counts rows" do
    deliver("subscription.past_due", "past_due", "01")
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :billing, :past_due]])
    prev = Application.get_env(:engram, :billing_enabled)
    Application.put_env(:engram, :billing_enabled, true)
    on_exit(fn -> Application.put_env(:engram, :billing_enabled, prev) end)

    Engram.PromEx.Dunning.execute_dunning_metrics()
    assert_received {[:engram, :billing, :past_due], ^ref, %{count: 1}, _}
  end
end
