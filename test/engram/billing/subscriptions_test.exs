defmodule Engram.Billing.SubscriptionsTest do
  use Engram.DataCase, async: true

  import Mox

  alias Engram.Billing.Subscriptions

  setup :verify_on_exit!

  describe "cancel/2" do
    test "calls Paddle with effective_from: :next_billing_period by default and an idempotency key" do
      user = insert(:user)
      sub = insert(:subscription, user: user, paddle_subscription_id: "sub_cancel_default")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn sub_id, effective_from, opts ->
        assert sub_id == sub.paddle_subscription_id
        assert effective_from == :next_billing_period
        assert is_binary(Keyword.get(opts, :idempotency_key))
        {:ok, %{effective_at: ~U[2026-07-01 00:00:00Z]}}
      end)

      assert {:ok, %{effective_at: %DateTime{}}} = Subscriptions.cancel(user)
    end

    test "returns {:error, :no_active_subscription} when user has no paddle_subscription_id" do
      user = insert(:user)
      assert {:error, :no_active_subscription} = Subscriptions.cancel(user)
    end

    test "returns {:error, :no_active_subscription} when subscription row exists but paddle_subscription_id is nil" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: nil)
      assert {:error, :no_active_subscription} = Subscriptions.cancel(user)
    end

    test "Paddle error returns {:error, :paddle_unavailable}" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_cancel_err")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ ->
        {:error, :http_500}
      end)

      assert {:error, :paddle_unavailable} = Subscriptions.cancel(user)
    end

    test "Paddle 4xx bubbles as {:error, {:paddle_error, status, body}}" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_cancel_422")

      body = %{
        "error" => %{"code" => "subscription_locked", "detail" => "Subscription is locked"}
      }

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ ->
        {:error, {:paddle_error, 422, body}}
      end)

      assert {:error, {:paddle_error, 422, ^body}} = Subscriptions.cancel(user)
    end
  end

  # The fields of Paddle's `PATCH /subscriptions/{id}/preview` reply we read,
  # with amounts as sandbox sent them on 2027-01-01 (strings, in cents).
  defp paddle_preview(immediate_totals, next_grand_total) do
    %{
      "next_billed_at" => "2027-02-02T02:10:48.041Z",
      "immediate_transaction" => %{"details" => %{"totals" => immediate_totals}},
      "next_transaction" => %{"details" => %{"totals" => %{"grand_total" => next_grand_total}}}
    }
  end

  defp preview(data) do
    user = insert(:user)
    insert(:subscription, user: user)
    expect(Engram.Paddle.ClientMock, :preview_subscription_update, fn _, _, _ -> {:ok, data} end)
    Subscriptions.preview_plan_change(user, "pri_new")
  end

  describe "preview_plan_change/2" do
    test "calls Paddle preview with items + prorated_immediately mode" do
      user = insert(:user)
      sub = insert(:subscription, user: user, paddle_subscription_id: "sub_preview_ok")

      expect(Engram.Paddle.ClientMock, :preview_subscription_update, fn sub_id, items, opts ->
        assert sub_id == sub.paddle_subscription_id
        assert [%{price_id: "pri_new", quantity: 1}] = items
        assert Keyword.get(opts, :proration_billing_mode) == "prorated_immediately"

        {:ok, paddle_preview(%{"grand_total" => "354", "credit_to_balance" => "0"}, "762")}
      end)

      assert Subscriptions.preview_plan_change(user, "pri_new") ==
               {:ok,
                %{
                  immediate_charge_or_credit: 354,
                  new_total: 762,
                  next_billed_at: "2027-02-02T02:10:48.041Z"
                }}
    end

    test "a downgrade's credit to the balance is a negative amount today" do
      assert {:ok, %{immediate_charge_or_credit: -354, new_total: 408}} =
               preview(
                 paddle_preview(%{"grand_total" => "0", "credit_to_balance" => "354"}, "408")
               )
    end

    test "an upgrade fully paid from the balance charges nothing today" do
      assert {:ok, %{immediate_charge_or_credit: 0}} =
               preview(
                 paddle_preview(
                   %{"total" => "354", "grand_total" => "0", "credit_to_balance" => "0"},
                   "762"
                 )
               )
    end

    test "no immediate transaction charges nothing today" do
      data = %{paddle_preview(%{}, "762") | "immediate_transaction" => nil}
      assert {:ok, %{immediate_charge_or_credit: 0, new_total: 762}} = preview(data)
    end

    test "a reply without readable totals is an error, never a made-up amount" do
      ok = %{"grand_total" => "354", "credit_to_balance" => "0"}

      for data <- [
            paddle_preview(%{}, "762"),
            paddle_preview(ok, nil),
            %{paddle_preview(ok, "762") | "next_billed_at" => nil},
            %{paddle_preview(ok, "762") | "next_transaction" => nil},
            Map.delete(paddle_preview(ok, "762"), "immediate_transaction")
          ] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:error, :paddle_unavailable} = preview(data)
          end)

        assert log =~ "paddle_preview_unreadable"
      end
    end

    test "no active subscription returns {:error, :no_active_subscription}" do
      user = insert(:user)

      assert {:error, :no_active_subscription} =
               Subscriptions.preview_plan_change(user, "pri_new")
    end

    test "Paddle error returns {:error, :paddle_unavailable}" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_preview_err")

      expect(Engram.Paddle.ClientMock, :preview_subscription_update, fn _, _, _ ->
        {:error, :http_500}
      end)

      assert {:error, :paddle_unavailable} =
               Subscriptions.preview_plan_change(user, "pri_new")
    end

    test "Paddle 4xx bubbles as {:error, {:paddle_error, status, body}}" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_preview_422")

      body = %{"error" => %{"code" => "invalid_field", "detail" => "items is invalid"}}

      expect(Engram.Paddle.ClientMock, :preview_subscription_update, fn _, _, _ ->
        {:error, {:paddle_error, 400, body}}
      end)

      assert {:error, {:paddle_error, 400, ^body}} =
               Subscriptions.preview_plan_change(user, "pri_new")
    end

    test "Paddle 5xx bubbles as {:error, {:paddle_error, status, body}}" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_preview_503")

      expect(Engram.Paddle.ClientMock, :preview_subscription_update, fn _, _, _ ->
        {:error, {:paddle_error, 503, %{}}}
      end)

      assert {:error, {:paddle_error, 503, %{}}} =
               Subscriptions.preview_plan_change(user, "pri_new")
    end

    test "back-compat: 2-tuple {:paddle_error, status} normalizes to 3-tuple with empty body" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_preview_legacy")

      expect(Engram.Paddle.ClientMock, :preview_subscription_update, fn _, _, _ ->
        {:error, {:paddle_error, 422}}
      end)

      assert {:error, {:paddle_error, 422, %{}}} =
               Subscriptions.preview_plan_change(user, "pri_new")
    end
  end

  describe "reverse_cancel/1" do
    test "calls Paddle update with scheduled_change: nil + idempotency key" do
      user = insert(:user)
      sub = insert(:subscription, user: user, paddle_subscription_id: "sub_reverse_ok")

      expect(Engram.Paddle.ClientMock, :update_subscription, fn sub_id, items, opts ->
        assert sub_id == sub.paddle_subscription_id
        assert items == []
        assert Keyword.fetch!(opts, :scheduled_change) == nil
        assert is_binary(Keyword.fetch!(opts, :idempotency_key))
        {:ok, %{scheduled_change: nil}}
      end)

      assert {:ok, %{scheduled_change: nil}} = Subscriptions.reverse_cancel(user)
    end

    test "no active subscription returns {:error, :no_active_subscription}" do
      user = insert(:user)
      assert {:error, :no_active_subscription} = Subscriptions.reverse_cancel(user)
    end

    test "Paddle error returns {:error, :paddle_unavailable}" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_reverse_err")

      expect(Engram.Paddle.ClientMock, :update_subscription, fn _, _, _ ->
        {:error, :http_500}
      end)

      assert {:error, :paddle_unavailable} = Subscriptions.reverse_cancel(user)
    end
  end

  describe "confirm_plan_change/2" do
    test "calls Paddle update with idempotency key + items" do
      user = insert(:user)
      sub = insert(:subscription, user: user, paddle_subscription_id: "sub_confirm_ok")

      expect(Engram.Paddle.ClientMock, :update_subscription, fn sub_id, items, opts ->
        assert sub_id == sub.paddle_subscription_id
        assert [%{price_id: "pri_new", quantity: 1}] = items
        assert is_binary(Keyword.get(opts, :idempotency_key))
        {:ok, %{transaction_id: "txn_abc"}}
      end)

      assert {:ok, %{transaction_id: "txn_abc"}} =
               Subscriptions.confirm_plan_change(user, "pri_new")
    end

    test "no active subscription returns {:error, :no_active_subscription}" do
      user = insert(:user)

      assert {:error, :no_active_subscription} =
               Subscriptions.confirm_plan_change(user, "pri_new")
    end

    test "Paddle error returns {:error, :paddle_unavailable}" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_confirm_err")

      expect(Engram.Paddle.ClientMock, :update_subscription, fn _, _, _ ->
        {:error, :http_500}
      end)

      assert {:error, :paddle_unavailable} =
               Subscriptions.confirm_plan_change(user, "pri_new")
    end
  end
end
