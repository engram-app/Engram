defmodule Engram.BillingTest do
  # async: false — the "user override caching" tests exercise OverrideCache's
  # node-global ETS table (evict_all/0 in on_exit), and their query-count
  # assertions depend on cache warm/cold state no concurrent module may
  # perturb. (PlanCache's equivalent tests live in Engram.Billing.PlanCacheTest,
  # non-async for the same reason.)
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.Billing
  alias Engram.Billing.LimitKeys
  alias Engram.Billing.Subscription
  alias Engram.Repo

  setup :verify_on_exit!

  describe "tier_from_subscription/1" do
    setup do
      # Wipe any per-process dedupe state from previous tests.
      Process.delete(:engram_unknown_price_ids_seen)
      :ok
    end

    test "logs paddle_unknown_price_id once per unknown price per process" do
      paddle_sub_unknown = fn id ->
        %{"items" => [%{"price" => %{"id" => id}}]}
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          # Three calls with the same unknown price ID — must log only once.
          # Unknown returns {:error, :unknown_price_id} so the caller can
          # decide what to do (typically: do NOT mutate the user's tier and
          # alert ops) rather than silently coercing to a tier.
          assert {:error, :unknown_price_id} ==
                   Billing.tier_from_subscription(paddle_sub_unknown.("pri_unknown_a"))

          assert {:error, :unknown_price_id} ==
                   Billing.tier_from_subscription(paddle_sub_unknown.("pri_unknown_a"))

          assert {:error, :unknown_price_id} ==
                   Billing.tier_from_subscription(paddle_sub_unknown.("pri_unknown_a"))

          # A different unknown price → should also log once.
          assert {:error, :unknown_price_id} ==
                   Billing.tier_from_subscription(paddle_sub_unknown.("pri_unknown_b"))
        end)

      occurrences = log |> String.split("paddle_unknown_price_id") |> length() |> Kernel.-(1)

      assert occurrences == 2,
             "expected 2 error logs (one per unique unknown id), got #{occurrences}"

      assert log =~ "pri_unknown_a"
      assert log =~ "pri_unknown_b"
    end

    test "does NOT log for known price IDs" do
      starter_id = Application.get_env(:engram, :paddle_starter_monthly_price_id)
      pro_id = Application.get_env(:engram, :paddle_pro_monthly_price_id)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :starter} ==
                   Billing.tier_from_subscription(%{
                     "items" => [%{"price" => %{"id" => starter_id}}]
                   })

          assert {:ok, :pro} ==
                   Billing.tier_from_subscription(%{"items" => [%{"price" => %{"id" => pro_id}}]})
        end)

      refute log =~ "paddle_unknown_price_id"
    end

    test "returns {:ok, :starter} for starter monthly price id" do
      starter = Application.get_env(:engram, :paddle_starter_monthly_price_id)

      assert {:ok, :starter} =
               Billing.tier_from_subscription(%{"items" => [%{"price" => %{"id" => starter}}]})
    end

    test "returns {:ok, :personal} for both personal price ids" do
      for id <- ["pri_personal_monthly_test", "pri_personal_annual_test"] do
        assert {:ok, :personal} ==
                 Billing.tier_from_subscription(%{"items" => [%{"price" => %{"id" => id}}]})
      end
    end

    test "an unset price id never matches a payload without one" do
      old = Application.get_env(:engram, :paddle_personal_monthly_price_id)
      Application.put_env(:engram, :paddle_personal_monthly_price_id, nil)
      on_exit(fn -> Application.put_env(:engram, :paddle_personal_monthly_price_id, old) end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unknown_price_id} ==
                 Billing.tier_from_subscription(%{"items" => [%{"price" => %{"id" => nil}}]})
      end)
    end

    test "returns {:ok, :pro} for pro monthly price id" do
      pro = Application.get_env(:engram, :paddle_pro_monthly_price_id)

      assert {:ok, :pro} =
               Billing.tier_from_subscription(%{"items" => [%{"price" => %{"id" => pro}}]})
    end

    test "returns {:error, :unknown_price_id} for unknown price id" do
      assert {:error, :unknown_price_id} =
               Billing.tier_from_subscription(%{
                 "items" => [%{"price" => %{"id" => "pri_unknown_xyz"}}]
               })
    end

    test "returns {:error, :unknown_price_id} for malformed payload" do
      assert {:error, :unknown_price_id} = Billing.tier_from_subscription(%{})
    end
  end

  describe "with_subscription/1" do
    test "loads the row once so later tier reads skip the DB" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")

      loaded = Billing.with_subscription(user)
      assert %Subscription{tier: "pro"} = loaded.subscription
      assert Billing.tier(loaded) == :pro
    end

    test "loads nil for a user without a subscription (still memoized)" do
      assert %{subscription: nil} = Billing.with_subscription(insert(:user))
    end

    test "leaves the user untouched when neither billing nor limits apply (self-host)" do
      put_flag(:limits_enforced, false)
      put_flag(:billing_enabled, false)

      user = insert(:user)
      assert Billing.with_subscription(user) == user
    end

    # The onboarding gate reads tier/1 whenever billing is on, so the auth
    # pipeline preloads even with limits switched off.
    test "loads when billing is enabled even if limits are not enforced" do
      put_flag(:limits_enforced, false)
      put_flag(:billing_enabled, true)

      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      assert %Subscription{tier: "pro"} = Billing.with_subscription(user).subscription
    end

    # A self-host operator can opt into limits (ENGRAM_LIMITS_ENFORCED=true)
    # without billing; every limit check then resolves a tier.
    test "loads when limits are enforced even if billing is disabled" do
      put_flag(:limits_enforced, true)
      put_flag(:billing_enabled, false)

      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      assert %Subscription{tier: "pro"} = Billing.with_subscription(user).subscription
    end

    defp put_flag(key, value) do
      prev = Application.fetch_env(:engram, key)
      Application.put_env(:engram, key, value)

      on_exit(fn ->
        case prev do
          {:ok, v} -> Application.put_env(:engram, key, v)
          :error -> Application.delete_env(:engram, key)
        end
      end)
    end
  end

  # The one paid-plan rule: onboarding's plan gate and its Free start both
  # ask this instead of matching tiers themselves.
  describe "paid?/1" do
    test "true for an entitled paid subscription" do
      user = build(:user) |> with_subscription(tier: "pro", status: "active")
      assert Billing.paid?(user)
    end

    test "false with no subscription, on Free, or canceled" do
      refute Billing.paid?(build(:user, free_tier_accepted_at: nil))
      refute Billing.paid?(build(:user, free_tier_accepted_at: DateTime.utc_now()))

      refute build(:user, free_tier_accepted_at: DateTime.utc_now())
             |> with_subscription(tier: "pro", status: "canceled")
             |> Billing.paid?()
    end
  end

  describe "tier/1" do
    test "returns :starter when user has active starter subscription" do
      user = build(:user) |> with_subscription(tier: "starter", status: "active")
      assert Billing.tier(user) == :starter
    end

    test "an entitled personal subscription is a paid plan" do
      for status <- Billing.entitled_statuses() do
        user = build(:user) |> with_subscription(tier: "personal", status: status)
        assert Billing.tier(user) == :personal
        assert Billing.paid?(user)
      end

      refute Billing.paid?(build(:user) |> with_subscription(tier: "personal", status: "paused"))
    end

    test "the database stores a personal subscription" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "personal", status: "active")
      assert Billing.tier(Engram.Accounts.get_user!(user.id)) == :personal
    end

    test "returns :pro when user has active pro subscription" do
      user = build(:user) |> with_subscription(tier: "pro", status: "active")
      assert Billing.tier(user) == :pro
    end

    test "returns :free when no subscription (un-onboarded or self-host)" do
      user = build(:user, free_tier_accepted_at: nil)
      assert Billing.tier(user) == :free
    end

    test "returns :free when free_tier_accepted_at set" do
      user = build(:user, free_tier_accepted_at: DateTime.utc_now())
      assert Billing.tier(user) == :free
    end

    test "returns :free when subscription is canceled" do
      user =
        build(:user, free_tier_accepted_at: DateTime.utc_now())
        |> with_subscription(tier: "pro", status: "canceled")

      assert Billing.tier(user) == :free
    end

    test "returns :pro when subscription is trialing (trial grants the paid tier)" do
      user = build(:user) |> with_subscription(tier: "pro", status: "trialing")
      assert Billing.tier(user) == :pro
    end

    test "returns :starter when subscription is trialing on starter" do
      user = build(:user) |> with_subscription(tier: "starter", status: "trialing")
      assert Billing.tier(user) == :starter
    end

    test "returns :pro when subscription is past_due (grace window keeps access)" do
      user = build(:user) |> with_subscription(tier: "pro", status: "past_due")
      assert Billing.tier(user) == :pro
    end

    test "returns :free when subscription is paused" do
      user = build(:user) |> with_subscription(tier: "pro", status: "paused")
      assert Billing.tier(user) == :free
    end
  end

  describe "plan_state/1" do
    test "lists the blocked extensions so clients can skip them up front" do
      assert ".exe" in Billing.plan_state(build(:user)).blocked_extensions
    end

    test "advertises no blocked extensions under ATTACHMENT_MIME_BYPASS" do
      prev = Application.get_env(:engram, :attachment_mime_bypass)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:engram, :attachment_mime_bypass),
          else: Application.put_env(:engram, :attachment_mime_bypass, prev)
      end)

      Application.put_env(:engram, :attachment_mime_bypass, true)
      assert Billing.plan_state(build(:user)).blocked_extensions == []
      # The web app reads the same list off the sync features.
      assert EngramWeb.UserChannel.features().blocked_extensions == []
    end

    test "free user: all MIME types allowed, numeric caps present" do
      user = build(:user, free_tier_accepted_at: nil)
      state = Billing.plan_state(user)
      assert state.tier == :free
      assert state.attachments_all_types == true
      assert is_integer(state.max_file_bytes)
      assert is_integer(state.attachment_bytes_cap) or is_nil(state.attachment_bytes_cap)
    end

    test "pro user: all attachment types" do
      user = build(:user) |> with_subscription(tier: "pro", status: "active")
      state = Billing.plan_state(user)
      assert state.tier == :pro
      assert state.attachments_all_types == true
    end

    test "the retired legacy field is not published" do
      # CONTRACT step: `attachments_text_only` was the restriction-shaped
      # spelling, shipped alongside the grant-shaped one so plugin builds
      # predating the rename kept working. The released plugin reads
      # `attachments_all_types` and only falls back when it is absent, so the
      # old field is gone. Asserted rather than merely deleted: silently
      # re-adding it would resurrect the inverted-boolean class that cost
      # self-hosters every image and PDF.
      # `plan_state/1` builds a fixed map literal with no tier branch, so the
      # published key set cannot vary by tier — one user proves it.
      state = Billing.plan_state(build(:user, free_tier_accepted_at: nil))
      refute Map.has_key?(state, :attachments_text_only)
    end
  end

  describe "inactivity_warnings_exempt?/1" do
    test "self-host is exempt: no free-tier dunning on your own server" do
      prev = Application.get_env(:engram, :limits_enforced, true)
      Application.put_env(:engram, :limits_enforced, false)
      on_exit(fn -> Application.put_env(:engram, :limits_enforced, prev) end)

      assert Billing.inactivity_warnings_exempt?(build(:user, free_tier_accepted_at: nil))
    end

    test "Free is not exempt, paid tiers are" do
      refute Billing.inactivity_warnings_exempt?(build(:user, free_tier_accepted_at: nil))

      assert Billing.inactivity_warnings_exempt?(
               build(:user)
               |> with_subscription(tier: "pro", status: "active")
             )
    end

    test "an unreadable override leaves the user ALONE (opposite fail direction)" do
      # Deliberately not fail-closed. Refusing this grant means mailing someone
      # about inactivity and starting the deletion clock, so an unreadable value
      # must not trigger it. Contrast attachments_all_types?/1, where refusing
      # only costs an upload.
      user = insert(:user, free_tier_accepted_at: nil)

      insert(:user_limit_override,
        user: user,
        key: "inactivity_warnings_exempt",
        value: %{"v" => "nonsense"},
        reason: "malformed on purpose",
        set_by: "test"
      )

      assert Billing.inactivity_warnings_exempt?(user)
    end
  end

  describe "capabilities plan_limits" do
    # The web app tells a user what an upgrade buys before it refuses a file
    # ("Starter: 200 MB, Pro: 500 MB"), so the paid tiers' numbers ride along.
    test "lists the paid tiers' file and storage limits" do
      user = insert(:user, free_tier_accepted_at: nil)

      assert Billing.capabilities(user).plan_limits == %{
               "personal" => %{
                 "max_file_bytes" => Billing.tier_cap(:personal, :max_file_bytes),
                 "attachment_bytes_cap" => Billing.tier_cap(:personal, :attachment_bytes_cap)
               },
               "starter" => %{
                 "max_file_bytes" => Billing.tier_cap(:starter, :max_file_bytes),
                 "attachment_bytes_cap" => Billing.tier_cap(:starter, :attachment_bytes_cap)
               },
               "pro" => %{
                 "max_file_bytes" => Billing.tier_cap(:pro, :max_file_bytes),
                 "attachment_bytes_cap" => Billing.tier_cap(:pro, :attachment_bytes_cap)
               }
             }

      assert Billing.capabilities(user).plan_limits["pro"]["max_file_bytes"] == 524_288_000
    end

    for unset <- [nil, ""] do
      test "omits Personal when its price is #{inspect(unset)}" do
        old = Application.get_env(:engram, :paddle_personal_monthly_price_id)
        Application.put_env(:engram, :paddle_personal_monthly_price_id, unquote(unset))
        on_exit(fn -> Application.put_env(:engram, :paddle_personal_monthly_price_id, old) end)

        limits = Billing.capabilities(insert(:user)).plan_limits
        assert limits |> Map.keys() |> Enum.sort() == ["pro", "starter"]
        assert Billing.price_ids().personal.monthly == nil
      end
    end
  end

  describe "the helper and the capabilities map cannot drift" do
    # `capabilities/1` does NOT call attachments_all_types?/1 — it resolves
    # every key generically through normalize_capability/2. That is the split
    # that produced the original bug (plan_state said allowed, capabilities
    # said restricted, and the plugin believed capabilities). Nothing in the
    # types binds the two paths, so this test does.
    for {tier, opts} <- [
          free: [free_tier_accepted_at: nil],
          personal: [subscription: {"personal", "active"}],
          starter: [subscription: {"starter", "active"}],
          pro: [subscription: {"pro", "active"}]
        ] do
      test "#{tier}: capabilities agrees with the helper" do
        user =
          case unquote(opts)[:subscription] do
            nil -> insert(:user, free_tier_accepted_at: nil)
            {t, s} -> insert(:user) |> with_subscription(tier: t, status: s)
          end

        assert Billing.capabilities(user).limits["attachments_all_types"] ==
                 Billing.attachments_all_types?(user)
      end
    end

    test "and they still agree with enforcement off" do
      prev = Application.get_env(:engram, :limits_enforced, true)
      Application.put_env(:engram, :limits_enforced, false)
      on_exit(fn -> Application.put_env(:engram, :limits_enforced, prev) end)

      user = insert(:user, free_tier_accepted_at: nil)

      assert Billing.capabilities(user).limits["attachments_all_types"] ==
               Billing.attachments_all_types?(user)

      assert Billing.attachments_all_types?(user)
    end
  end

  describe "attachments_all_types?/1 fails closed" do
    test "a malformed override does not grant the paid surface" do
      # Overrides are operator-written JSON. A string "false" instead of the
      # boolean must not read as "not false, therefore granted" — that is the
      # fail-open shape, and the `== true` code this replaced refused it.
      user = insert(:user, free_tier_accepted_at: nil)

      insert(:user_limit_override,
        user: user,
        key: "attachments_all_types",
        value: %{"v" => "false"},
        reason: "malformed on purpose",
        set_by: "test"
      )

      refute Billing.attachments_all_types?(user)
    end

    test "an explicit true override grants" do
      user = insert(:user, free_tier_accepted_at: nil)

      insert(:user_limit_override,
        user: user,
        key: "attachments_all_types",
        value: %{"v" => true},
        reason: "grant",
        set_by: "test"
      )

      assert Billing.attachments_all_types?(user)
    end
  end

  describe "self-host (enforcement off) grants every capability" do
    setup do
      prev = Application.get_env(:engram, :limits_enforced, true)
      Application.put_env(:engram, :limits_enforced, false)
      on_exit(fn -> Application.put_env(:engram, :limits_enforced, prev) end)
      :ok
    end

    test "attachments_all_types? is true even for an otherwise-Free user" do
      # The regression. `attachments_text_only` was restriction-shaped, and
      # `normalize_capability(:boolean, :unlimited)` returns `true` for every
      # boolean — so turning enforcement OFF turned the restriction ON, and
      # self-hosters silently lost every image and PDF while their own server
      # would have accepted them.
      user = build(:user, free_tier_accepted_at: nil)
      assert Billing.attachments_all_types?(user)
    end

    test "plan_state and capabilities agree — they used to disagree" do
      user = insert(:user, free_tier_accepted_at: nil)

      state = Billing.plan_state(user)
      caps = Billing.capabilities(user)

      assert state.attachments_all_types == true
      assert caps.limits["attachments_all_types"] == true
    end

    test "no boolean capability resolves to a restriction" do
      user = insert(:user, free_tier_accepted_at: nil)
      caps = Billing.capabilities(user)

      for key <- LimitKeys.all(), LimitKeys.type(key) == :boolean do
        assert caps.limits[Atom.to_string(key)] == true,
               "#{key} is not granted with enforcement off"
      end
    end
  end

  describe "active?/1 (re-purposed: suspension-only)" do
    test "true for Free user (no subscription, not suspended)" do
      user = build(:user, free_tier_accepted_at: nil, suspended_at: nil)
      assert Billing.active?(user)
    end

    test "true for Pro user (not suspended)" do
      user =
        build(:user, suspended_at: nil)
        |> with_subscription(tier: "pro", status: "active")

      assert Billing.active?(user)
    end

    test "false when suspended" do
      user =
        build(:user,
          free_tier_accepted_at: DateTime.utc_now(),
          suspended_at: DateTime.utc_now()
        )

      refute Billing.active?(user)
    end
  end

  describe "get_subscription/1" do
    test "returns nil for user with no subscription" do
      user = insert(:user)
      assert Billing.get_subscription(user) == nil
    end

    test "returns subscription for user" do
      user = insert(:user)
      sub = insert(:subscription, user: user)
      result = Billing.get_subscription(user)
      assert result.id == sub.id
    end
  end

  describe "trial_days_remaining/1" do
    test "returns days remaining for trialing subscription" do
      user = insert(:user)
      period_end = DateTime.add(DateTime.utc_now(), 5, :day)
      insert(:subscription, user: user, status: "trialing", current_period_end: period_end)
      days = Billing.trial_days_remaining(user)
      assert days >= 4 and days <= 5
    end

    test "returns 0 for user with no subscription" do
      user = insert(:user)
      assert Billing.trial_days_remaining(user) == 0
    end

    test "returns 0 for user with active (non-trial) subscription" do
      user = insert(:user)
      insert(:subscription, user: user, status: "active")
      assert Billing.trial_days_remaining(user) == 0
    end
  end

  describe "create_portal_session/1" do
    test "returns portal URL from the Paddle client" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_customer_id: "ctm_portal_test")

      expect(Engram.Paddle.ClientMock, :create_customer_portal_session, fn "ctm_portal_test" ->
        {:ok, "https://customer-portal.paddle.com/abc"}
      end)

      assert {:ok, "https://customer-portal.paddle.com/abc"} = Billing.create_portal_session(user)
    end

    test "returns :no_subscription when user has no subscription" do
      user = insert(:user)
      assert {:error, :no_subscription} = Billing.create_portal_session(user)
    end

    test "propagates client errors" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_customer_id: "ctm_err")

      expect(Engram.Paddle.ClientMock, :create_customer_portal_session, fn _ ->
        {:error, {:paddle_error, 500}}
      end)

      assert {:error, {:paddle_error, 500}} = Billing.create_portal_session(user)
    end

    test "propagates :paddle_not_configured when api key is missing" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_customer_id: "ctm_unconfig")

      expect(Engram.Paddle.ClientMock, :create_customer_portal_session, fn _ ->
        {:error, :paddle_not_configured}
      end)

      assert {:error, :paddle_not_configured} = Billing.create_portal_session(user)
    end
  end

  describe "subscription_detail/1" do
    test "normalizes the Paddle subscription for the user" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :get_subscription, fn "sub_dev" ->
        {:ok,
         %{
           "id" => "sub_dev",
           "status" => "active",
           "currency_code" => "USD",
           "next_billed_at" => "2026-06-27T07:00:00Z",
           "billing_cycle" => %{"interval" => "month", "frequency" => 1},
           "scheduled_change" => nil,
           "recurring_transaction_details" => %{"totals" => %{"total" => "2000"}}
         }}
      end)

      assert {:ok, detail} = Billing.subscription_detail(user)
      assert detail.next_billed_at == "2026-06-27T07:00:00Z"
      assert detail.amount == "2000"
      assert detail.currency == "USD"
      assert detail.billing_cycle == %{interval: "month", frequency: 1}
      assert detail.scheduled_change == nil
    end

    test "surfaces a scheduled cancellation" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_cancel")

      expect(Engram.Paddle.ClientMock, :get_subscription, fn "sub_cancel" ->
        {:ok,
         %{
           "id" => "sub_cancel",
           "status" => "active",
           "currency_code" => "USD",
           "scheduled_change" => %{
             "action" => "cancel",
             "effective_at" => "2026-06-27T07:00:00Z"
           }
         }}
      end)

      assert {:ok, detail} = Billing.subscription_detail(user)
      assert detail.scheduled_change == %{action: "cancel", effective_at: "2026-06-27T07:00:00Z"}
    end

    test "returns :no_subscription when the user has none" do
      assert {:error, :no_subscription} = Billing.subscription_detail(insert(:user))
    end

    test "propagates client errors" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_err")

      expect(Engram.Paddle.ClientMock, :get_subscription, fn _ ->
        {:error, {:paddle_error, 500}}
      end)

      assert {:error, {:paddle_error, 500}} = Billing.subscription_detail(user)
    end
  end

  describe "billing_history/1" do
    test "normalizes transactions and extracts the card from the latest payment" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:ok,
         [
           %{
             "id" => "txn_2",
             "status" => "completed",
             "billed_at" => "2026-05-27T07:00:00Z",
             "invoice_id" => "inv_2",
             "details" => %{"totals" => %{"grand_total" => "2000", "currency_code" => "USD"}},
             "payments" => [
               %{
                 "method_details" => %{
                   "type" => "card",
                   "card" => %{
                     "type" => "visa",
                     "last4" => "4242",
                     "expiry_month" => 12,
                     "expiry_year" => 2027
                   }
                 }
               }
             ]
           },
           %{
             "id" => "txn_1",
             "status" => "completed",
             "billed_at" => "2026-04-27T07:00:00Z",
             "invoice_id" => "inv_1",
             "details" => %{"totals" => %{"grand_total" => "2000", "currency_code" => "USD"}},
             "payments" => []
           }
         ]}
      end)

      assert {:ok, %{payment_method: pm, transactions: txns}} = Billing.billing_history(user)
      assert pm.card_brand == "visa"
      assert pm.last4 == "4242"
      assert pm.exp_month == 12
      assert pm.exp_year == 2027
      assert length(txns) == 2
      assert hd(txns).id == "txn_2"
      assert hd(txns).amount == "2000"
      assert hd(txns).currency == "USD"
      assert hd(txns).status == "completed"
      assert hd(txns).invoice_available == true
    end

    test "flags zero-value and not-completed transactions as having no invoice" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:ok,
         [
           Engram.Fixtures.paddle_transaction("txn_trial", %{grand_total: "0"}),
           Engram.Fixtures.paddle_transaction("txn_due", %{status: "past_due"}),
           Engram.Fixtures.paddle_transaction("txn_paid")
         ]}
      end)

      assert {:ok, %{transactions: txns}} = Billing.billing_history(user)

      assert Enum.map(txns, &{&1.id, &1.invoice_available}) ==
               [{"txn_trial", false}, {"txn_due", false}, {"txn_paid", true}]
    end

    # History follows the Paddle customer, not the current subscription: a
    # resubscribed user still sees the canceled subscription's transactions.
    test "lists by customer, so a prior subscription's transactions show" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_new",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:ok,
         [
           Engram.Fixtures.paddle_transaction("txn_new"),
           Engram.Fixtures.paddle_transaction("txn_old_sub")
         ]}
      end)

      assert {:ok, %{transactions: txns}} = Billing.billing_history(user)
      assert Enum.map(txns, & &1.id) == ["txn_new", "txn_old_sub"]
    end

    test "payment_method is nil when no card payment is present" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_nopm")

      expect(Engram.Paddle.ClientMock, :list_transactions, fn _ ->
        {:ok, [%{"id" => "txn_x", "status" => "completed", "payments" => []}]}
      end)

      assert {:ok, %{payment_method: nil, transactions: [_]}} = Billing.billing_history(user)
    end

    test "returns :no_subscription when the user has none" do
      assert {:error, :no_subscription} = Billing.billing_history(insert(:user))
    end
  end

  describe "transaction_invoice_url/2" do
    test "returns the invoice URL when the transaction belongs to the user" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:ok,
         [
           Engram.Fixtures.paddle_transaction("txn_2"),
           Engram.Fixtures.paddle_transaction("txn_1")
         ]}
      end)

      expect(Engram.Paddle.ClientMock, :get_transaction_invoice, fn "txn_2" ->
        {:ok, "https://paddle.com/invoice/txn_2.pdf"}
      end)

      assert {:ok, "https://paddle.com/invoice/txn_2.pdf"} =
               Billing.transaction_invoice_url(user, "txn_2")
    end

    test "rejects a transaction id that does not belong to the user (IDOR guard)" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:ok, [Engram.Fixtures.paddle_transaction("txn_2")]}
      end)

      # get_transaction_invoice must NOT be called for a foreign id.
      assert {:error, :not_found} = Billing.transaction_invoice_url(user, "txn_999")
    end

    # Paddle issues no invoice for a zero-value transaction (every $0 trial
    # start) and answers the invoice fetch with 404 not_found.
    test "maps a Paddle 404 on the invoice fetch of an owned transaction to :no_invoice" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:ok, [Engram.Fixtures.paddle_transaction("txn_trial")]}
      end)

      expect(Engram.Paddle.ClientMock, :get_transaction_invoice, fn "txn_trial" ->
        {:error, {:paddle_error, 404, %{"error" => %{"code" => "not_found"}}}}
      end)

      assert {:error, :no_invoice} = Billing.transaction_invoice_url(user, "txn_trial")
    end

    # Paddle: "Invoice PDFs aren't available for zero-value transactions" and
    # the PDF "is available for transactions that are completed". Asking for
    # any other invoice can only fail, so it must not reach Paddle at all
    # (get_transaction_invoice has no expectation: a call fails the test).
    for {label, attrs} <- [
          {"a zero-value transaction", %{grand_total: "0"}},
          {"a draft transaction", %{status: "draft"}},
          {"a ready transaction", %{status: "ready"}},
          {"a past_due transaction", %{status: "past_due"}},
          {"a canceled transaction", %{status: "canceled"}}
        ] do
      test "returns :no_invoice without calling Paddle for #{label}" do
        user = insert(:user)

        insert(:subscription,
          user: user,
          paddle_subscription_id: "sub_dev",
          paddle_customer_id: "ctm_dev"
        )

        expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
          {:ok, [Engram.Fixtures.paddle_transaction("txn_x", unquote(Macro.escape(attrs)))]}
        end)

        assert {:error, :no_invoice} = Billing.transaction_invoice_url(user, "txn_x")
      end
    end

    test "a billed (manual collection) transaction fetches its invoice" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:ok, [Engram.Fixtures.paddle_transaction("txn_b", %{status: "billed"})]}
      end)

      expect(Engram.Paddle.ClientMock, :get_transaction_invoice, fn "txn_b" ->
        {:ok, "https://paddle.com/invoice/txn_b.pdf"}
      end)

      assert {:ok, _} = Billing.transaction_invoice_url(user, "txn_b")
    end

    test "a Paddle 404 on the transaction list stays a Paddle error, not :no_invoice" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :list_transactions, fn "ctm_dev" ->
        {:error, {:paddle_error, 404, %{}}}
      end)

      assert {:error, {:paddle_error, 404, %{}}} =
               Billing.transaction_invoice_url(user, "txn_trial")
    end
  end

  describe "portal_action_url/2" do
    setup do
      urls = %{
        "general" => %{"overview" => "https://p/overview"},
        "subscriptions" => [
          %{
            "id" => "sub_dev",
            "cancel_subscription" => "https://p/cancel",
            "update_subscription_payment_method" => "https://p/update"
          }
        ]
      }

      {:ok, urls: urls}
    end

    # Cancels go through the in-app dialog, which asks for a reason; the
    # portal's cancel page skips it.
    test "never hands out the cancel deep link", %{urls: urls} do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_customer_id: "ctm_dev",
        paddle_subscription_id: "sub_dev"
      )

      expect(Engram.Paddle.ClientMock, :get_portal_session, fn "ctm_dev" -> {:ok, urls} end)
      assert {:ok, "https://p/overview"} = Billing.portal_action_url(user, "cancel")
    end

    test "returns the update-payment deep link", %{urls: urls} do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_customer_id: "ctm_dev",
        paddle_subscription_id: "sub_dev"
      )

      expect(Engram.Paddle.ClientMock, :get_portal_session, fn "ctm_dev" -> {:ok, urls} end)
      assert {:ok, "https://p/update"} = Billing.portal_action_url(user, "update_payment")
    end

    test "falls back to the overview URL for the overview action", %{urls: urls} do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_customer_id: "ctm_dev",
        paddle_subscription_id: "sub_dev"
      )

      expect(Engram.Paddle.ClientMock, :get_portal_session, fn "ctm_dev" -> {:ok, urls} end)
      assert {:ok, "https://p/overview"} = Billing.portal_action_url(user, "overview")
    end

    test "returns :no_subscription when the user has none" do
      assert {:error, :no_subscription} = Billing.portal_action_url(insert(:user), "cancel")
    end
  end

  describe "update_payment_transaction/1" do
    test "returns the Paddle transaction id for the in-app overlay" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_dev",
        paddle_customer_id: "ctm_dev"
      )

      expect(Engram.Paddle.ClientMock, :get_update_payment_transaction, fn "sub_dev" ->
        {:ok, %{"id" => "txn_update_1", "checkout" => %{"url" => "https://pay.paddle.com/x"}}}
      end)

      assert {:ok, "txn_update_1"} = Billing.update_payment_transaction(user)
    end

    test "returns :no_subscription when the user has none" do
      assert {:error, :no_subscription} = Billing.update_payment_transaction(insert(:user))
    end

    test "propagates client errors" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_err")

      expect(Engram.Paddle.ClientMock, :get_update_payment_transaction, fn _ ->
        {:error, {:paddle_error, 500}}
      end)

      assert {:error, {:paddle_error, 500}} = Billing.update_payment_transaction(user)
    end
  end

  describe "upsert_from_paddle_event/1" do
    test "subscription.created inserts a new row with custom_data" do
      user = insert(:user)

      event = %{
        "event_type" => "subscription.created",
        "event_id" => "ntf_create_1",
        "data" => %{
          "id" => "sub_paddle_1",
          "status" => "trialing",
          "customer_id" => "ctm_paddle_1",
          "items" => [
            %{"price" => %{"id" => "pri_starter_monthly_test"}, "status" => "trialing"}
          ],
          "current_billing_period" => %{
            "starts_at" => "2026-05-13T00:00:00Z",
            "ends_at" => "2026-05-20T00:00:00Z"
          },
          "custom_data" => checkout_custom_data(user.id, %{"affiliate_ref" => "ref_abc"})
        }
      }

      assert {:ok, %Subscription{} = sub} = Billing.upsert_from_paddle_event(event)
      assert sub.user_id == user.id
      assert sub.paddle_customer_id == "ctm_paddle_1"
      assert sub.paddle_subscription_id == "sub_paddle_1"
      assert sub.tier == "starter"
      assert sub.status == "trialing"
      # The binding token is checked, not stored.
      assert sub.custom_data == %{"user_id" => user.id, "affiliate_ref" => "ref_abc"}
      # A new plan can lift the index cap: the backfill starts now.
      assert_enqueued(worker: Engram.Workers.ReconcileEmbeddings)
    end

    test "retried subscription.created preserves original custom_data (affiliate attribution)" do
      user = insert(:user)

      first_event = %{
        "event_type" => "subscription.created",
        "data" => %{
          "id" => "sub_retry_1",
          "status" => "trialing",
          "customer_id" => "ctm_retry_1",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-05-20T00:00:00Z"},
          "custom_data" => checkout_custom_data(user.id, %{"affiliate_ref" => "rf_original"})
        }
      }

      assert {:ok, _} = Billing.upsert_from_paddle_event(first_event)

      # Paddle redelivers the same checkout's custom_data (still signed) with
      # different attribution keys: the stored attribution must not change.
      retry_event =
        put_in(
          first_event,
          ["data", "custom_data"],
          checkout_custom_data(user.id, %{"affiliate_ref" => "rf_replay"})
        )

      assert {:ok, _} = Billing.upsert_from_paddle_event(retry_event)

      # Re-fetch — Ecto's on_conflict struct return reflects the changeset, not
      # the DB. The DB row is what we care about.
      reloaded = Billing.get_subscription(user)
      assert reloaded.custom_data["affiliate_ref"] == "rf_original"

      # A created replay with its custom_data emptied names no owner at all.
      empty_replay = put_in(first_event, ["data", "custom_data"], %{})
      assert {:error, :missing_user_id} = Billing.upsert_from_paddle_event(empty_replay)
      assert Billing.get_subscription(user).custom_data["affiliate_ref"] == "rf_original"
    end

    test "subscription.created accepts user_id as string in custom_data" do
      user = insert(:user)

      event = %{
        "event_type" => "subscription.created",
        "data" => %{
          "id" => "sub_paddle_2",
          "status" => "active",
          "customer_id" => "ctm_paddle_2",
          "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-06-13T00:00:00Z"},
          "custom_data" => checkout_custom_data(to_string(user.id))
        }
      }

      assert {:ok, %Subscription{tier: "pro"}} = Billing.upsert_from_paddle_event(event)
    end

    test "subscription.created with a signed user_id inserts the row" do
      user = insert(:user)
      sig = Phoenix.Token.sign(EngramWeb.Endpoint, "paddle_checkout", user.id)

      event = binding_event("sub_bind_ok", %{"user_id" => user.id, "sig" => sig})

      assert {:ok, %Subscription{paddle_subscription_id: "sub_bind_ok"}} =
               Billing.upsert_from_paddle_event(event)
    end

    test "subscription.created with an unsigned, tampered or foreign sig is rejected" do
      user = insert(:user)
      other = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_bind_existing",
        status: "canceled",
        tier: "starter"
      )

      own_sig = Phoenix.Token.sign(EngramWeb.Endpoint, "paddle_checkout", user.id)
      other_sig = Phoenix.Token.sign(EngramWeb.Endpoint, "paddle_checkout", other.id)
      wrong_salt = Phoenix.Token.sign(EngramWeb.Endpoint, "other_purpose", user.id)

      for custom <- [
            %{"user_id" => user.id},
            %{"user_id" => user.id, "sig" => own_sig <> "x"},
            %{"user_id" => user.id, "sig" => other_sig},
            %{"user_id" => user.id, "sig" => wrong_salt},
            %{"user_id" => user.id, "sig" => 123}
          ] do
        assert {:error, :unverified_user_binding} =
                 Billing.upsert_from_paddle_event(binding_event("sub_bind_bad", custom))
      end

      row = Repo.with_tenant!(user.id, fn -> Repo.get_by!(Subscription, user_id: user.id) end)
      assert row.paddle_subscription_id == "sub_bind_existing"
      assert row.status == "canceled"
    end

    test "subscription.created with an expired sig is rejected" do
      user = insert(:user)

      expired =
        Phoenix.Token.sign(EngramWeb.Endpoint, "paddle_checkout", user.id,
          signed_at: System.system_time(:second) - 31 * 86_400
        )

      assert {:error, :unverified_user_binding} =
               Billing.upsert_from_paddle_event(
                 binding_event("sub_bind_expired", %{"user_id" => user.id, "sig" => expired})
               )

      assert Billing.get_subscription(user) == nil
    end

    test "an event for a stored subscription applies without a sig" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_bind_known",
        status: "active"
      )

      updated =
        "sub_bind_known"
        |> binding_event(%{"user_id" => user.id})
        |> Map.put("event_type", "subscription.updated")
        |> put_in(["data", "status"], "past_due")

      assert {:ok, %Subscription{status: "past_due"}} = Billing.upsert_from_paddle_event(updated)

      canceled =
        updated
        |> Map.put("event_type", "subscription.canceled")
        |> put_in(["data", "status"], "canceled")
        |> put_in(["data", "custom_data"], %{})

      assert {:ok, %Subscription{status: "canceled"}} = Billing.upsert_from_paddle_event(canceled)
    end

    defp binding_event(sub_id, custom_data) do
      %{
        "event_type" => "subscription.created",
        "data" => %{
          "id" => sub_id,
          "status" => "active",
          "customer_id" => "ctm_" <> sub_id,
          "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-06-13T00:00:00Z"},
          "custom_data" => custom_data
        }
      }
    end

    test "subscription.created without user_id returns :missing_user_id" do
      event = %{
        "event_type" => "subscription.created",
        "data" => %{
          "id" => "sub_paddle_3",
          "status" => "trialing",
          "customer_id" => "ctm_paddle_3",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-05-20T00:00:00Z"},
          "custom_data" => %{}
        }
      }

      assert {:error, :missing_user_id} = Billing.upsert_from_paddle_event(event)
    end

    test "subscription.updated mutates the existing row" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_upd_1", status: "trialing")

      event = %{
        "event_type" => "subscription.updated",
        "data" => %{
          "id" => "sub_upd_1",
          "status" => "past_due",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:ok, %Subscription{status: "past_due", tier: "pro"} = sub} =
               Billing.upsert_from_paddle_event(event)

      # The forwarder reads the pre-update state to name the change.
      assert sub.previous == %{tier: "starter", status: "trialing"}

      # An upgrade can lift the index cap: the backfill starts now.
      assert_enqueued(worker: Engram.Workers.ReconcileEmbeddings)
    end

    test "a trial then a cancel mints no embed tokens" do
      user = insert(:user)
      {:ok, 0} = Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)

      created = %{
        "event_type" => "subscription.created",
        "data" => %{
          "id" => "sub_bucket_1",
          "status" => "trialing",
          "customer_id" => "ctm_bucket_1",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"},
          "custom_data" => checkout_custom_data(user.id)
        }
      }

      assert {:ok, _} = Billing.upsert_from_paddle_event(created)

      canceled =
        created
        |> Map.put("event_type", "subscription.canceled")
        |> put_in(["data", "status"], "canceled")

      assert {:ok, %Subscription{status: "canceled"}} = Billing.upsert_from_paddle_event(canceled)

      user = Engram.Repo.reload!(user, skip_tenant_check: true)
      assert Billing.tier(user) == :free
      # Only wall-clock refill (~0.19 tokens/s), never a fresh 6M.
      assert Engram.UsageMeters.bucket_available(user.id, 6_000_000) < 100
    end

    test "subscription.canceled marks the row canceled" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_can_1", status: "active")

      event = %{
        "event_type" => "subscription.canceled",
        "data" => %{
          "id" => "sub_can_1",
          "status" => "canceled",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:ok, %Subscription{status: "canceled"} = sub} =
               Billing.upsert_from_paddle_event(event)

      assert sub.previous == %{tier: "starter", status: "active"}
    end

    # The Free stamp failing (`:not_found`) must not roll back the cancel:
    # Paddle's state is the truth, and the webhook is not retried.
    test "subscription.canceled still cancels when the Free stamp is not taken" do
      user = insert(:user, free_tier_accepted_at: nil)
      insert(:subscription, user: user, paddle_subscription_id: "sub_can_nf", status: "active")
      Engram.FreeStampBlock.block!()

      event = %{
        "event_type" => "subscription.canceled",
        "data" => %{
          "id" => "sub_can_nf",
          "status" => "canceled",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:ok, %Subscription{status: "canceled"}} = Billing.upsert_from_paddle_event(event)

      assert %Subscription{status: "canceled"} =
               Engram.Repo.get_by!(Subscription, [paddle_subscription_id: "sub_can_nf"],
                 skip_tenant_check: true
               )
    end

    test "subscription.updated for unknown id without custom_data.user_id returns :missing_user_id" do
      event = %{
        "event_type" => "subscription.updated",
        "data" => %{
          "id" => "sub_does_not_exist",
          "status" => "active",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:error, :missing_user_id} = Billing.upsert_from_paddle_event(event)
    end

    test "unknown event types return {:ok, :ignored}" do
      event = %{"event_type" => "transaction.completed", "data" => %{}}
      assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
    end

    # Adjustments carry no custom_data, so the owner is found through the
    # subscription they belong to. Nothing is written.
    test "adjustment.* resolves the owner's subscription and changes nothing" do
      user = insert(:user)
      sub = insert(:subscription, user: user, paddle_subscription_id: "sub_adj_1")

      for type <- ~w(adjustment.created adjustment.updated) do
        event = %{
          "event_type" => type,
          "data" => %{"subscription_id" => "sub_adj_1", "action" => "refund"}
        }

        assert {:ok, %Subscription{id: id, status: "active"}} =
                 Billing.upsert_from_paddle_event(event)

        assert id == sub.id
      end
    end

    # 14-day money-back guarantee: a full refund ends the plan. Paddle does not
    # cancel a subscription when its transaction is refunded, so we cancel it
    # and the canceled entity runs through the subscription.canceled path.
    defp refund_event(type, sub_id, overrides) do
      %{
        "event_type" => type,
        "data" =>
          Map.merge(
            %{
              "id" => "adj_full_1",
              "action" => "refund",
              "type" => "full",
              "status" => "approved",
              "subscription_id" => sub_id,
              "transaction_id" => "txn_first"
            },
            overrides
          )
      }
    end

    # The customer's billed history as Paddle lists it, newest first: the
    # checkout charge that started `sub_id`, then one renewal of it. `extra`
    # is appended (older entries).
    defp expect_history(sub_id, extra \\ []) do
      expect(Engram.Paddle.ClientMock, :list_transactions, fn _customer_id ->
        {:ok,
         [
           paid_txn("txn_renew", sub_id, "subscription_recurring", "2026-09-01T10:00:00Z"),
           paid_txn("txn_other_sub", "sub_older", "web", "2026-01-01T10:00:00Z"),
           paid_txn("txn_first", sub_id, "web", "2026-08-01T10:00:00Z")
         ] ++ extra}
      end)
    end

    defp paid_txn(id, sub_id, origin, billed_at, grand_total \\ "1500") do
      %{
        "id" => id,
        "status" => "completed",
        "subscription_id" => sub_id,
        "origin" => origin,
        "billed_at" => billed_at,
        "details" => %{"totals" => %{"grand_total" => grand_total}}
      }
    end

    # A trial (or 100%-off) checkout bills $0 first; the money-back refund is
    # of the first PAID charge, so the $0 one must not count as "first".
    test "a $0 trial transaction before the first paid charge does not hide it" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_trial_1", status: "active")

      trial = paid_txn("txn_trial", "sub_trial_1", "web", "2026-07-18T10:00:00Z", "0")
      expect_history("sub_trial_1", [trial])

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn "sub_trial_1", :immediately, _ ->
        {:ok, canceled_entity("sub_trial_1")}
      end)

      assert {:ok, %Subscription{status: "canceled"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_trial_1", %{})
               )
    end

    test "with a $0 trial first, a full refund of a renewal still keeps the plan" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_trial_2", status: "active")

      trial = paid_txn("txn_trial", "sub_trial_2", "web", "2026-07-18T10:00:00Z", "0")
      expect_history("sub_trial_2", [trial])

      assert {:ok, %Subscription{status: "active"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_trial_2", %{
                   "transaction_id" => "txn_renew"
                 })
               )
    end

    test "an unpaid past_due transaction is not the first charge" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_pd_1", status: "active")

      unpaid =
        "txn_unpaid"
        |> paid_txn("sub_pd_1", "web", "2026-07-18T10:00:00Z")
        |> Map.put("status", "past_due")

      expect_history("sub_pd_1", [unpaid])

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn "sub_pd_1", :immediately, _ ->
        {:ok, canceled_entity("sub_pd_1")}
      end)

      assert {:ok, %Subscription{status: "canceled"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_pd_1", %{})
               )
    end

    defp canceled_entity(sub_id) do
      %{
        "id" => sub_id,
        "status" => "canceled",
        "customer_id" => "ctm_x",
        "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
        "current_billing_period" => nil
      }
    end

    test "an approved full refund cancels the subscription now and drops the user to Free" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_refund_1", status: "active")

      expect_history("sub_refund_1")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn "sub_refund_1",
                                                                :immediately,
                                                                opts ->
        assert is_binary(Keyword.fetch!(opts, :idempotency_key))
        {:ok, canceled_entity("sub_refund_1")}
      end)

      for type <- ~w(adjustment.created adjustment.updated) do
        assert {:ok, %Subscription{status: "canceled"}} =
                 Billing.upsert_from_paddle_event(refund_event(type, "sub_refund_1", %{}))
      end

      user = Engram.Repo.reload!(user, skip_tenant_check: true)
      assert Billing.tier(user) == :free
    end

    # Only the money-back case ends the plan: a full refund of the charge that
    # started the subscription. Support can fully refund one renewal, upgrade
    # or duplicate charge and the plan must stay.
    test "a full refund of a renewal does not cancel the subscription" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_renew_1", status: "active")

      expect_history("sub_renew_1")
      # No cancel_subscription expectation: calling Paddle here fails the test.

      assert {:ok, %Subscription{status: "active"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_renew_1", %{
                   "transaction_id" => "txn_renew"
                 })
               )

      user = Engram.Repo.reload!(user, skip_tenant_check: true)
      assert Billing.tier(user) == :starter
    end

    # Our refund cancel, then Paddle's own subscription.canceled for the same
    # change: one downgrade, not two.
    test "a repeat cancel of an already canceled row emits no second downgrade" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_twice", status: "active")
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :tier_downgraded]])

      event = %{"event_type" => "subscription.canceled", "data" => canceled_entity("sub_twice")}

      assert {:ok, %Subscription{status: "canceled"}} = Billing.upsert_from_paddle_event(event)
      assert {:ok, %Subscription{status: "canceled"}} = Billing.upsert_from_paddle_event(event)

      assert_received {[:engram, :tier_downgraded], ^ref, _, _}
      refute_received {[:engram, :tier_downgraded], ^ref, _, _}
    end

    # The refund cancel must stamp the ordering column, or a subscription.updated
    # from before the refund, delivered late, passes the guard and re-grants.
    test "a delayed pre-refund subscription.updated does not re-grant after the refund cancel" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_refund_order",
        status: "active",
        last_event_occurred_at: ~U[2026-08-01 10:00:00.000000Z]
      )

      expect_history("sub_refund_order")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn "sub_refund_order", _, _ ->
        {:ok,
         Map.merge(canceled_entity("sub_refund_order"), %{
           "updated_at" => "2026-08-05T10:00:00.000000Z",
           "canceled_at" => "2026-08-05T10:00:00.000000Z"
         })}
      end)

      assert {:ok, %Subscription{status: "canceled"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_refund_order", %{})
               )

      late_update = %{
        "event_type" => "subscription.updated",
        "occurred_at" => "2026-08-03T10:00:00.000000Z",
        "data" => Map.put(canceled_entity("sub_refund_order"), "status", "active")
      }

      assert {:ok, :stale} = Billing.upsert_from_paddle_event(late_update)
      assert %{status: "canceled"} = Billing.get_subscription(user)
    end

    test "a full refund whose transaction cannot be looked up is reported as an error" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_refund_4", status: "active")

      expect(Engram.Paddle.ClientMock, :list_transactions, fn _ ->
        {:error, :paddle_unavailable}
      end)

      assert {:error, {:adjustment_lookup_failed, :paddle_unavailable}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_refund_4", %{})
               )
    end

    test "a partial, pending or credit adjustment leaves the subscription alone" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_refund_2", status: "active")

      for overrides <- [
            %{"type" => "partial"},
            %{"status" => "pending_approval"},
            %{"status" => "rejected"},
            %{"action" => "credit"}
          ] do
        assert {:ok, %Subscription{status: "active"}} =
                 Billing.upsert_from_paddle_event(
                   refund_event("adjustment.updated", "sub_refund_2", overrides)
                 )
      end
    end

    test "a chargeback cancels at once; a chargeback warning does not" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_cb_1", status: "active")

      warning = %{"action" => "chargeback_warning", "type" => "full"}

      assert {:ok, %Subscription{status: "active"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.created", "sub_cb_1", warning)
               )

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn "sub_cb_1", :immediately, _ ->
        {:ok, canceled_entity("sub_cb_1")}
      end)

      # A chargeback can be partial: the dispute still ends the plan.
      chargeback = %{"id" => "adj_cb_1", "action" => "chargeback", "type" => "partial"}

      assert {:ok, %Subscription{status: "canceled"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.created", "sub_cb_1", chargeback)
               )

      user = Engram.Repo.reload!(user, skip_tenant_check: true)
      assert Billing.tier(user) == :free
    end

    test "a repeat or late adjustment after the cancel is a no-op" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_late_1", status: "canceled")

      # No cancel_subscription expectation: calling Paddle here fails the test.
      for type <- ~w(adjustment.created adjustment.updated),
          overrides <- [%{}, %{"action" => "chargeback"}] do
        assert {:ok, %Subscription{status: "canceled"}} =
                 Billing.upsert_from_paddle_event(refund_event(type, "sub_late_1", overrides))
      end
    end

    test "a full refund whose Paddle cancel fails is reported as an error" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_refund_3", status: "active")

      expect_history("sub_refund_3")
      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ -> {:error, :timeout} end)

      assert {:error, {:adjustment_cancel_failed, :paddle_unavailable}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_refund_3", %{})
               )
    end

    # Paddle refuses the cancel because the subscription is already canceled
    # there (a concurrent duplicate adjustment, or a lost canceled webhook):
    # apply Paddle's state instead of retrying for two days.
    test "a 4xx on the refund cancel applies Paddle's canceled state" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_4xx_1", status: "active")

      expect_history("sub_4xx_1")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ ->
        {:error,
         {:paddle_error, 400,
          %{"error" => %{"code" => "subscription_is_canceled_action_invalid"}}}}
      end)

      expect(Engram.Paddle.ClientMock, :get_subscription, fn "sub_4xx_1" ->
        {:ok, canceled_entity("sub_4xx_1")}
      end)

      assert {:ok, %Subscription{status: "canceled"}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_4xx_1", %{})
               )

      # Access is removed, not just the row flipped.
      assert Billing.tier(Engram.Repo.reload!(user, skip_tenant_check: true)) == :free
    end

    # Paddle's lock errors say "wait, then try again" (409 renewal/processing/
    # consent lock, 400 pending refund): they must stay retryable, and the
    # follow-up read is skipped since its answer would only say "active".
    test "a Paddle lock error on the refund cancel stays transient" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_lock", status: "active")

      for {status, code} <- [
            {409, "subscription_locked_renewal"},
            {409, "subscription_locked_processing"},
            {409, "subscription_locked_consent_review_period"},
            {400, "subscription_outstanding_pending_refund"},
            {409, nil}
          ] do
        expect_history("sub_lock")
        body = if code, do: %{"error" => %{"code" => code}}, else: %{}

        expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ ->
          {:error, {:paddle_error, status, body}}
        end)

        # Retryable: the follow-up read that settles a permanent 4xx never runs.
        expect(Engram.Paddle.ClientMock, :get_subscription, 0, fn _ -> {:ok, %{}} end)

        assert {:error, {:adjustment_cancel_failed, {:paddle_error, ^status, _}}} =
                 Billing.upsert_from_paddle_event(
                   refund_event("adjustment.updated", "sub_lock", %{})
                 )
      end
    end

    # #2220 reports this lock on a refund cancel, and waiting never lifts it.
    # Paddle documents that an immediate cancel replaces a scheduled change, so
    # this is a fallback, not proven against Paddle.
    test "a refund on a subscription with a scheduled cancel clears it, then cancels" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_sched", status: "active")
      paddle = locked_until_cleared("sub_sched", {:ok, %{}}, {:ok, canceled_entity("sub_sched")})

      assert {:ok, %Subscription{status: "canceled"}} = redeliver_refund("sub_sched")

      assert [{:cancel, first}, :clear, {:cancel, second}] = paddle_calls(paddle)
      # Under the same key Paddle could replay the lock error it answered.
      refute first == second
      assert Billing.tier(Engram.Repo.reload!(user, skip_tenant_check: true)) == :free
    end

    # The scheduled cancel may be gone by now, so the webhook must be retried,
    # and the cancel is put back in case the retries run out.
    test "a refund cancel that fails after the clear stays transient and is rescheduled" do
      lock = {:error, {:paddle_error, 400, pending_changes()}}
      down = {:error, :timeout}
      insert(:subscription, user: insert(:user), paddle_subscription_id: "sub_sched2")

      for {clear, cancel} <- [{down, nil}, {{:ok, %{}}, lock}, {{:ok, %{}}, down}] do
        paddle = locked_until_cleared("sub_sched2", clear, cancel)

        assert {:error, {:adjustment_cancel_failed, _}} = redeliver_refund("sub_sched2")
        assert List.last(paddle_calls(paddle)) == :reschedule
        assert renewal_stopped?(paddle)
      end
    end

    # Acked, not retried: Paddle will never accept the immediate cancel. The
    # customer's own scheduled cancel must survive, or they are charged again.
    test "a permanent refusal after the clear keeps the period-end cancel, on every delivery" do
      insert(:subscription, user: insert(:user), paddle_subscription_id: "sub_keep")
      paddle = locked_until_cleared("sub_keep", {:ok, %{}}, {:error, {:paddle_error, 422, %{}}})

      for delivery <- 1..2 do
        assert {:error, {:adjustment_cancel_rejected, 422}} = redeliver_refund("sub_keep")
        assert renewal_stopped?(paddle)

        assert [{:cancel, _}, :clear, {:cancel, _}, :reschedule] =
                 paddle |> paddle_calls() |> Enum.drop(4 * (delivery - 1))
      end
    end

    # The retry finds no lock, only the refusal: it must still see that nothing
    # stops the renewal, and schedule the cancel then.
    test "a failed reschedule is logged and retried, and the retry reschedules" do
      insert(:subscription, user: insert(:user), paddle_subscription_id: "sub_lost")

      paddle =
        locked_until_cleared(
          "sub_lost",
          {:ok, %{}},
          {:error, {:paddle_error, 422, %{}}},
          [{:error, :timeout}, {:error, {:paddle_error, 500, %{}}}, {:ok, %{}}]
        )

      for _ <- 1..2 do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:error, {:adjustment_cancel_failed, _}} = redeliver_refund("sub_lost")
          end)

        assert log =~ "[error]"
        assert log =~ "paddle_period_end_cancel_failed"
        refute renewal_stopped?(paddle)
      end

      assert {:error, {:adjustment_cancel_rejected, 422}} = redeliver_refund("sub_lost")
      assert renewal_stopped?(paddle)
    end

    # A second delivery ended it between our clear and our cancel.
    test "a subscription canceled meanwhile is applied, not reported as a lost cancel" do
      insert(:subscription, user: insert(:user), paddle_subscription_id: "sub_raced")
      gone = %{"error" => %{"code" => "subscription_is_canceled_action_invalid"}}
      refused = {:error, {:paddle_error, 400, gone}}
      locked_until_cleared("sub_raced", {:ok, %{}}, refused, [refused])

      stub(Engram.Paddle.ClientMock, :get_subscription, fn "sub_raced" ->
        {:ok, canceled_entity("sub_raced")}
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %Subscription{status: "canceled"}} = redeliver_refund("sub_raced")
        end)

      refute log =~ "paddle_period_end_cancel_failed"
    end

    defp pending_changes, do: %{"error" => %{"code" => "subscription_locked_pending_changes"}}

    defp redeliver_refund(sub_id) do
      expect_history(sub_id)
      Billing.upsert_from_paddle_event(refund_event("adjustment.updated", sub_id, %{}))
    end

    # A subscription with a cancel scheduled: Paddle refuses the immediate
    # cancel until that is removed. `clear` answers the removal, `cancel` the
    # immediate cancel after it, `reschedule` each period-end cancel in turn.
    defp locked_until_cleared(sub_id, clear, cancel, reschedule \\ []) do
      {:ok, paddle} =
        Agent.start_link(fn -> %{scheduled?: true, reschedule: reschedule, calls: []} end)

      called = fn call -> Agent.update(paddle, &%{&1 | calls: [call | &1.calls]}) end

      schedule = fn answer, value ->
        if match?({:ok, _}, answer), do: Agent.update(paddle, &%{&1 | scheduled?: value})
        answer
      end

      stub(Engram.Paddle.ClientMock, :cancel_subscription, fn
        ^sub_id, :immediately, opts ->
          called.({:cancel, opts[:idempotency_key]})

          if renewal_stopped?(paddle),
            do: {:error, {:paddle_error, 400, pending_changes()}},
            else: cancel

        ^sub_id, :next_billing_period, _opts ->
          called.(:reschedule)

          paddle
          |> Agent.get_and_update(fn state ->
            {answer, rest} = List.pop_at(state.reschedule, 0, {:ok, %{}})
            {answer, %{state | reschedule: rest}}
          end)
          |> schedule.(true)
      end)

      stub(Engram.Paddle.ClientMock, :update_subscription, fn ^sub_id, [], opts ->
        assert Keyword.fetch!(opts, :scheduled_change) == nil
        called.(:clear)
        schedule.(clear, false)
      end)

      stub(Engram.Paddle.ClientMock, :get_subscription, fn ^sub_id ->
        change = if renewal_stopped?(paddle), do: %{"action" => "cancel"}
        {:ok, %{"id" => sub_id, "status" => "active", "scheduled_change" => change}}
      end)

      paddle
    end

    defp paddle_calls(paddle), do: paddle |> Agent.get(& &1.calls) |> Enum.reverse()
    defp renewal_stopped?(paddle), do: Agent.get(paddle, & &1.scheduled?)

    test "a failed follow-up read after a 4xx on the refund cancel stays transient" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_4xx_get", status: "active")

      expect_history("sub_4xx_get")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ ->
        {:error,
         {:paddle_error, 400,
          %{"error" => %{"code" => "subscription_is_canceled_action_invalid"}}}}
      end)

      expect(Engram.Paddle.ClientMock, :get_subscription, fn _ -> {:error, :timeout} end)

      assert {:error, {:adjustment_cancel_failed, :timeout}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_4xx_get", %{})
               )
    end

    test "a 4xx on the refund cancel for a sub Paddle still holds live is rejected" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_4xx_2", status: "active")

      expect_history("sub_4xx_2")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, :immediately, _ ->
        {:error, {:paddle_error, 422, %{}}}
      end)

      # Nothing is scheduled at Paddle, so the plan would renew after a refund.
      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, :next_billing_period, _ ->
        {:ok, %{}}
      end)

      expect(Engram.Paddle.ClientMock, :get_subscription, fn "sub_4xx_2" ->
        {:ok, Map.put(canceled_entity("sub_4xx_2"), "status", "active")}
      end)

      assert {:error, {:adjustment_cancel_rejected, 422}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_4xx_2", %{})
               )
    end

    test "a 429 on the refund cancel stays transient" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_429", status: "active")

      expect_history("sub_429")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ ->
        {:error, {:paddle_error, 429, %{}}}
      end)

      assert {:error, {:adjustment_cancel_failed, {:paddle_error, 429, _}}} =
               Billing.upsert_from_paddle_event(
                 refund_event("adjustment.updated", "sub_429", %{})
               )
    end

    test "adjustment.* with no known subscription is ignored" do
      for data <- [%{"subscription_id" => "sub_nope"}, %{"subscription_id" => nil}] do
        event = %{"event_type" => "adjustment.created", "data" => data}
        assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
      end
    end
  end

  # Sequential delivery never raises: the second insert sees the committed
  # row at the `ON CONFLICT (user_id)` arbiter and takes the guarded conflict
  # update (`upsert_conflict_query/1`), which skips the older created.
  test "an older created after a stored activated is skipped by the conflict guard" do
    user = insert(:user)
    activated = race_event("subscription.activated", user, "active", "2026-10-29T06:17:01Z")
    assert {:ok, %Subscription{}} = Billing.upsert_from_paddle_event(activated)

    created = race_event("subscription.created", user, "trialing", "2026-10-29T06:17:00Z")

    assert {:ok, :stale} = Billing.upsert_from_paddle_event(created)

    assert %{status: "active", last_event_occurred_at: ~U[2026-10-29 06:17:01.000000Z]} =
             Billing.get_subscription(user)
  end

  # #2312: Paddle sends subscription.created and subscription.activated
  # milliseconds apart, and two web tasks handle them at once. Both pass the
  # `ON CONFLICT (user_id)` arbiter check before either commits, so the second
  # insert raises a plain unique violation on the OTHER unique index
  # (paddle_subscription_id) instead of taking the conflict update. One
  # connection cannot interleave two inserts that way, so the race is staged:
  # the sibling event lands right after the handler's pre-read (a telemetry
  # hook on that query), and a trigger raises the exact error Postgres raises
  # in the race whenever a row already holds the inserted paddle id.
  describe "upsert_from_paddle_event/1: concurrent insert race (#2312)" do
    setup do
      Repo.query!("""
      CREATE FUNCTION pg_temp.paddle_id_race() RETURNS trigger AS $$
      BEGIN
        IF EXISTS (SELECT 1 FROM subscriptions
                   WHERE paddle_subscription_id = NEW.paddle_subscription_id) THEN
          RAISE unique_violation
            USING CONSTRAINT = 'subscriptions_paddle_subscription_id_index';
        END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER paddle_id_race BEFORE INSERT ON subscriptions
      FOR EACH ROW EXECUTE FUNCTION pg_temp.paddle_id_race()
      """)

      :ok
    end

    test "activated racing created applies the newer status" do
      user = insert(:user)

      land_after_preread(
        race_event("subscription.created", user, "trialing", "2026-10-29T06:17:00Z")
      )

      event = race_event("subscription.activated", user, "active", "2026-10-29T06:17:01Z")

      assert {:ok, %Subscription{status: "active"}} = Billing.upsert_from_paddle_event(event)
      assert_received :sibling_landed

      assert %{status: "active", last_event_occurred_at: ~U[2026-10-29 06:17:01.000000Z]} =
               Billing.get_subscription(user)
    end

    test "canceled racing created applies the cancel" do
      user = insert(:user)

      land_after_preread(
        race_event("subscription.created", user, "active", "2026-10-29T06:17:00Z")
      )

      event = race_event("subscription.canceled", user, "canceled", "2026-10-29T06:17:01Z")

      assert {:ok, %Subscription{status: "canceled"}} = Billing.upsert_from_paddle_event(event)
      assert_received :sibling_landed
      assert %{status: "canceled"} = Billing.get_subscription(user)
    end

    test "an older event racing a newer row is skipped as stale" do
      user = insert(:user)

      land_after_preread(
        race_event("subscription.created", user, "active", "2026-10-29T06:17:01Z")
      )

      event = race_event("subscription.updated", user, "past_due", "2026-10-29T06:17:00Z")

      assert {:ok, :stale} = Billing.upsert_from_paddle_event(event)
      assert_received :sibling_landed

      assert %{status: "active", last_event_occurred_at: ~U[2026-10-29 06:17:01.000000Z]} =
               Billing.get_subscription(user)
    end

    # The likely incident order: activated wins, the older created loses.
    # created skips the pre-read, so the trigger alone stages it.
    test "an older created losing to activated is skipped as stale" do
      user = insert(:user)
      activated = race_event("subscription.activated", user, "active", "2026-10-29T06:17:01Z")
      assert {:ok, %Subscription{}} = Billing.upsert_from_paddle_event(activated)

      created = race_event("subscription.created", user, "trialing", "2026-10-29T06:17:00Z")

      assert {:ok, :stale} = Billing.upsert_from_paddle_event(created)

      assert %{status: "active", last_event_occurred_at: ~U[2026-10-29 06:17:01.000000Z]} =
               Billing.get_subscription(user)
    end

    # The insert path provisions a connector signup's vault once a plan
    # passes. When a non-passing event wins the insert, the losing activated
    # is what makes the plan pass, so the race path must provision too.
    test "activated losing to a canceled insert still provisions the connector vault" do
      # Pinned: runtime.exs derives it from PADDLE_API_KEY, and with billing
      # off every plan passes, so nothing would wait for the activated.
      prev = Application.get_env(:engram, :billing_enabled)
      Application.put_env(:engram, :billing_enabled, true)
      on_exit(fn -> Application.put_env(:engram, :billing_enabled, prev) end)

      # A lapsed payer: terms accepted, not on Free, no paid plan, so the
      # connector vault is still due and waits for a plan that passes.
      user = insert(:user, onboarding_profile: %{})
      {:ok, _} = Engram.Onboarding.accept_terms(user, "2026-05-15", %{})

      Repo.update_all(from(u in Engram.Accounts.User, where: u.id == ^user.id),
        set: [free_tier_accepted_at: nil]
      )

      Engram.Accounts.evict_user(user.id)

      {:ok, _} =
        Engram.Onboarding.set_profile(user, %{tools: ["chatgpt"], tools_prefilled: true})

      assert [] = Engram.Vaults.list_vaults(user)

      # Canceled with its period already over, so the winning insert's own
      # plan check fails and it provisions nothing.
      canceled =
        "subscription.canceled"
        |> race_event(user, "canceled", "2026-10-29T06:17:00Z")
        |> put_in(["data", "current_billing_period", "ends_at"], "2026-01-01T00:00:00Z")

      land_after_preread(canceled)

      event = race_event("subscription.activated", user, "active", "2026-10-29T06:17:01Z")

      assert {:ok, %Subscription{status: "active"}} = Billing.upsert_from_paddle_event(event)
      assert_received :sibling_landed
      assert [%{name: "My Vault"}] = Engram.Vaults.list_vaults(user)
    end

    # The conflicting row is gone (or hidden from the discovery read) by the
    # time it is re-read: a tagged transient error, logged so a discovery
    # policy regression shows up instead of failing quietly.
    test "a race whose row cannot be re-read is a tagged transient error" do
      user = insert(:user)

      Repo.query!("""
      CREATE OR REPLACE FUNCTION pg_temp.paddle_id_race() RETURNS trigger AS $$
      BEGIN
        RAISE unique_violation
          USING CONSTRAINT = 'subscriptions_paddle_subscription_id_index';
      END $$ LANGUAGE plpgsql
      """)

      event = race_event("subscription.activated", user, "active", "2026-10-29T06:17:01Z")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :subscription_insert_race} = Billing.upsert_from_paddle_event(event)
        end)

      assert log =~ "[warning]"
      assert log =~ "paddle_subscription_race_reread_missing"
    end

    test "a paddle id another user holds is refused and not overwritten" do
      owner = insert(:user)
      other = insert(:user)
      created = race_event("subscription.created", owner, "active", "2026-10-29T06:17:00Z")
      assert {:ok, _} = Billing.upsert_from_paddle_event(created)

      event = race_event("subscription.created", other, "trialing", "2026-10-29T06:17:01Z")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :paddle_subscription_owned_by_other_user} =
                   Billing.upsert_from_paddle_event(event)
        end)

      assert log =~ "[error]"
      assert log =~ "paddle_subscription_owned_by_other_user"

      assert %{status: "active", user_id: owner_id} = Billing.get_subscription(owner)
      assert owner_id == owner.id
      assert Billing.get_subscription(other) == nil
    end
  end

  defp race_event(type, user, status, occurred_at) do
    %{
      "event_type" => type,
      "occurred_at" => occurred_at,
      "data" => %{
        "id" => "sub_race",
        "status" => status,
        "customer_id" => "ctm_race",
        "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}],
        "current_billing_period" => %{"ends_at" => "2026-11-29T00:00:00Z"},
        "custom_data" => checkout_custom_data(user.id)
      }
    }
  end

  # Runs `sibling` once, in this process, right after the next query on
  # `subscriptions` (the handler's pre-read) returns.
  defp land_after_preread(sibling) do
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        id,
        [:engram, :repo, :query],
        &__MODULE__.race_hook/4,
        {self(), id, sibling}
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def race_hook(_event, _measurements, %{source: "subscriptions"}, {pid, id, sibling})
      when pid == self() do
    :telemetry.detach(id)
    # The pre-read runs in its own transaction (`Repo.as_discovery_role/2`),
    # which holds the sandbox connection, so the sibling lands once that
    # transaction ends: still after the pre-read and before the insert.
    # Its own process, like the sibling delivery it stands for: the pre-read's
    # role and tripwire state must not leak into the sibling. The sandbox
    # admits the Task through `$callers`. A raise here is swallowed (telemetry,
    # or the after-commit runner logs it), so the test asserts this message:
    # without it a failed sibling would leave a race test passing with no race.
    Engram.Repo.after_commit(fn ->
      {:ok, %Subscription{}} =
        fn -> Billing.upsert_from_paddle_event(sibling) end |> Task.async() |> Task.await()

      send(pid, :sibling_landed)
    end)
  end

  def race_hook(_event, _measurements, _metadata, _config), do: :ok

  # #1737 — every transaction.* event used to fall to the catch-all and return
  # {:ok, :ignored} with no warn line and no metric, so a checkout could stall
  # on the only revenue path we have and leave no trace. Reproduces the real
  # payload from obyor@yahoo.com, 2026-09-06 (txn_01m1tbrkx80gx2p3eq024jhd4x):
  # apple_pay, action_required, never captured, four attempts, found by hand
  # eleven days later.
  describe "upsert_from_paddle_event/1 — stalled checkouts (#1737)" do
    setup do
      :telemetry_test.attach_event_handlers(self(), [[:engram, :paddle, :checkout, :stalled]])
      :ok
    end

    defp txn_event(type, payment) do
      %{
        "event_type" => type,
        "data" => %{
          "id" => "txn_01m1tbrkx80gx2p3eq024jhd4x",
          "status" => "ready",
          "customer_id" => "ctm_01m1tbn199h8ke380rjbtagvd2",
          "payments" => [payment]
        }
      }
    end

    defp apple_pay(status, error_code \\ nil) do
      %{
        "status" => status,
        "error_code" => error_code,
        "method_details" => %{"type" => "apple_pay"}
      }
    end

    test "transaction.payment_failed logs a warn naming method and error code" do
      event = txn_event("transaction.payment_failed", apple_pay("error", "declined"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :checkout_stalled} = Billing.upsert_from_paddle_event(event)
        end)

      assert log =~ "checkout_payment_stalled"
      assert log =~ "apple_pay"
      assert log =~ "declined"
      assert log =~ "txn_01m1tbrkx80gx2p3eq024jhd4x"
    end

    # Reported, but NOT as a stall: a 3DS challenge in flight produces one of
    # these on every healthy EU card payment.
    test "transaction.updated with a payment at action_required is reported as its own event" do
      event = txn_event("transaction.updated", apple_pay("action_required"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :checkout_stalled} = Billing.upsert_from_paddle_event(event)
        end)

      assert log =~ "checkout_payment_action_required"
      refute log =~ "checkout_payment_stalled"
    end

    # loki_ship?/2 matches :warning; :warn falls through to false and would
    # stamp the wrong value on the line this whole clause exists to produce.
    test "the warn line is marked for Loki" do
      event = txn_event("transaction.payment_failed", apple_pay("error", "declined"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Billing.upsert_from_paddle_event(event)
        end)

      assert log =~ "loki_ship=true"
    end

    # subscription_payment_method_change carries a subscription_id while a
    # buyer is live in checkout, and never arrives as subscription.past_due.
    test "an interactive checkout on an existing subscription is still reported" do
      event = %{
        "event_type" => "transaction.payment_failed",
        "data" => %{
          "id" => "txn_pm_change",
          "customer_id" => "ctm_pm_change",
          "origin" => "subscription_payment_method_change",
          "subscription_id" => "sub_existing",
          "payments" => [apple_pay("error", "declined")]
        }
      }

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, :checkout_stalled} = Billing.upsert_from_paddle_event(event)
      end)

      assert_received {[:engram, :paddle, :checkout, :stalled], _, _, %{reason: :payment_failed}}
    end

    test "emits a counter tagged by reason and payment method" do
      event = txn_event("transaction.payment_failed", apple_pay("error", "declined"))

      ExUnit.CaptureLog.capture_log(fn ->
        Billing.upsert_from_paddle_event(event)
      end)

      assert_received {[:engram, :paddle, :checkout, :stalled], _ref, %{count: 1},
                       %{reason: :payment_failed, method: "apple_pay"}}
    end

    test "a healthy payment stays silent" do
      event = txn_event("transaction.updated", apple_pay("captured"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
        end)

      refute log =~ "checkout_payment_stalled"
      refute_received {[:engram, :paddle, :checkout, :stalled], _, _, _}
    end

    # The payments array is cumulative: Paddle's own transaction.completed
    # example carries [captured, error] after a successful retry. Reporting the
    # historical error would fire a stall alert on a checkout that got paid.
    test "an earlier failed attempt is not reported once a later one captured" do
      event = %{
        "event_type" => "transaction.updated",
        "data" => %{
          "id" => "txn_retried",
          "customer_id" => "ctm_retried",
          "payments" => [
            %{
              "status" => "captured",
              "error_code" => nil,
              "created_at" => "2026-09-06T03:22:00Z",
              "method_details" => %{"type" => "card"}
            },
            %{
              "status" => "error",
              "error_code" => "declined",
              "created_at" => "2026-09-06T03:21:00Z",
              "method_details" => %{"type" => "card"}
            }
          ]
        }
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
        end)

      refute log =~ "checkout_payment_stalled"
      refute_received {[:engram, :paddle, :checkout, :stalled], _, _, _}
    end

    # The array is cumulative, so reporting every stalled entry made the count
    # scale with retries rather than with stalled checkouts: the real 4-attempt
    # incident would have emitted 1+2+3+4 across its payment_failed events
    # alone. One event reports at most one attempt, the newest.
    test "reports only the newest attempt when several have failed" do
      event = %{
        "event_type" => "transaction.payment_failed",
        "data" => %{
          "id" => "txn_retries",
          "customer_id" => "ctm_retries",
          "payments" => [
            %{
              "status" => "error",
              "error_code" => "expired_card",
              "created_at" => "2026-09-06T03:21:54Z",
              "method_details" => %{"type" => "apple_pay"}
            },
            %{
              "status" => "error",
              "error_code" => "declined",
              "created_at" => "2026-09-06T03:20:31Z",
              "method_details" => %{"type" => "card"}
            }
          ]
        }
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :checkout_stalled} = Billing.upsert_from_paddle_event(event)
        end)

      assert log =~ "expired_card"
      refute log =~ "declined"

      assert_received {[:engram, :paddle, :checkout, :stalled], _ref, _m, %{method: "apple_pay"}}
      refute_received {[:engram, :paddle, :checkout, :stalled], _, _, _}
    end

    # A renewal decline is dunning, not checkout. subscription.past_due already
    # handles it, and telemetry.ex says :payment_failed may page on its own —
    # so letting renewals through would page at 3am for an expired card on an
    # existing subscriber, under a log name naming the wrong flow.
    test "a subscription renewal decline is not a stalled checkout" do
      event = %{
        "event_type" => "transaction.payment_failed",
        "data" => %{
          "id" => "txn_renewal",
          "customer_id" => "ctm_renewal",
          "origin" => "subscription_recurring",
          "subscription_id" => "sub_existing",
          "payments" => [
            %{
              "status" => "error",
              "error_code" => "expired_card",
              "method_details" => %{"type" => "card"}
            }
          ]
        }
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
        end)

      refute log =~ "checkout_payment_stalled"
      refute_received {[:engram, :paddle, :checkout, :stalled], _, _, _}
    end

    # 3DS runs action_required → authorized → captured. Reporting a stall while
    # the money is already reserved would alert on a checkout about to succeed.
    test "an authorized attempt counts as healthy, not stalled" do
      event = %{
        "event_type" => "transaction.updated",
        "data" => %{
          "id" => "txn_authorized",
          "customer_id" => "ctm_authorized",
          "payments" => [
            %{
              "status" => "authorized",
              "error_code" => nil,
              "created_at" => "2026-09-06T03:22:00Z",
              "method_details" => %{"type" => "card"}
            },
            %{
              "status" => "action_required",
              "error_code" => nil,
              "created_at" => "2026-09-06T03:21:00Z",
              "method_details" => %{"type" => "card"}
            }
          ]
        }
      }

      assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
      refute_received {[:engram, :paddle, :checkout, :stalled], _, _, _}
    end

    # A status we do not classify must not raise: the controller would rescue
    # it, skip mark_processed, and Paddle would retry the same payload forever.
    test "an unclassified payment status never raises" do
      event = %{
        "event_type" => "transaction.updated",
        "data" => %{
          "id" => "txn_odd",
          "customer_id" => "ctm_odd",
          "payments" => [%{"status" => "dropped", "method_details" => %{"type" => "card"}}]
        }
      }

      assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
    end

    test "a transaction event carrying no payments stays silent" do
      event = %{
        "event_type" => "transaction.updated",
        "data" => %{"id" => "txn_draft", "status" => "draft"}
      }

      assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
    end

    test "an unknown method still reports, tagged unknown" do
      payment = %{"status" => "error", "error_code" => "declined", "method_details" => nil}
      event = txn_event("transaction.payment_failed", payment)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, :checkout_stalled} = Billing.upsert_from_paddle_event(event)
      end)

      assert_received {[:engram, :paddle, :checkout, :stalled], _ref, _measure,
                       %{method: "unknown"}}
    end

    # The stalled-3DS alert (engram-infra #1157) fires on an action_required
    # transaction id that never shows up on a completed line. Without this line
    # every approved 3DS challenge would look abandoned.
    test "transaction.completed logs the transaction id for Loki" do
      event = txn_event("transaction.completed", apple_pay("captured"))
      # config/test.exs sets the logger to :warning. Safe globally: this module is async: false.
      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      log =
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
        end)

      assert log =~ "paddle_transaction_completed"
      assert log =~ "txn_01m1tbrkx80gx2p3eq024jhd4x"
      assert log =~ "loki_ship=true"
      refute_received {[:engram, :paddle, :checkout, :stalled], _, _, _}
    end

    test "transaction.completed with no data id does not raise" do
      event = %{"event_type" => "transaction.completed", "data" => %{}}

      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        assert {:ok, :ignored} = Billing.upsert_from_paddle_event(event)
      end)
    end
  end

  describe "upsert_from_paddle_event/1 — subscription broadcasts" do
    test "subscription.created broadcasts subscription_activated on user:{id} topic" do
      user = insert(:user)
      EngramWeb.Endpoint.subscribe("user:#{user.id}")

      event = %{
        "event_type" => "subscription.created",
        "data" => %{
          "id" => "sub_broadcast_1",
          "status" => "trialing",
          "customer_id" => "ctm_broadcast_1",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"},
          "custom_data" => checkout_custom_data(user.id)
        }
      }

      assert {:ok, _sub} = Billing.upsert_from_paddle_event(event)

      expected_topic = "user:#{user.id}"

      assert_receive %Phoenix.Socket.Broadcast{
        topic: ^expected_topic,
        event: "subscription_activated",
        payload: payload
      }

      assert payload.status == "trialing"
      assert payload.tier == "starter"
      assert payload.subscription_id == "sub_broadcast_1"

      # Plan snapshot is merged in so the plugin can re-gate attachments the
      # instant the subscription flips, without a follow-up fetch. The fields
      # mirror Billing.plan_state/1 (sans tier, which stays the string form).
      reloaded = Engram.Accounts.get_user(user.id)
      plan = Engram.Billing.plan_state(reloaded)
      # Whole-map comparison, not field-by-field. `indexed_notes_cap` was
      # omitted from the broadcast allowlist once and the effect was a Free
      # user being told their whole vault was searchable while only the oldest
      # 2,000 notes were indexed — a field-by-field test cannot see the field
      # nobody remembered to add.
      assert Map.drop(payload, [:tier, :status, :subscription_id]) ==
               Map.drop(plan, [:tier])

      assert is_boolean(payload.attachments_all_types)
    end

    test "subscription.updated broadcasts subscription_activated on user:{id} topic" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_upd_broadcast_1",
        status: "trialing",
        tier: "starter"
      )

      EngramWeb.Endpoint.subscribe("user:#{user.id}")

      event = %{
        "event_type" => "subscription.activated",
        "data" => %{
          "id" => "sub_upd_broadcast_1",
          "status" => "active",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:ok, %Subscription{status: "active"}} = Billing.upsert_from_paddle_event(event)

      expected_topic = "user:#{user.id}"

      assert_receive %Phoenix.Socket.Broadcast{
        topic: ^expected_topic,
        event: "subscription_activated",
        payload: payload
      }

      assert payload.status == "active"
      assert payload.subscription_id == "sub_upd_broadcast_1"
    end

    test "subscription.canceled force-disconnects live sockets" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_kick_cancel",
        status: "active",
        tier: "pro"
      )

      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      event = %{
        "event_type" => "subscription.canceled",
        "data" => %{
          "id" => "sub_kick_cancel",
          "status" => "canceled",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:ok, _} = Billing.upsert_from_paddle_event(event)

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    end

    test "subscription tier downgrade force-disconnects live sockets" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_kick_downgrade",
        status: "active",
        tier: "pro"
      )

      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      event = %{
        "event_type" => "subscription.updated",
        "data" => %{
          "id" => "sub_kick_downgrade",
          "status" => "active",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:ok, updated} = Billing.upsert_from_paddle_event(event)
      assert updated.tier == "starter"

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    end

    test "subscription update with identical tier+status does NOT broadcast disconnect" do
      user = insert(:user)

      insert(:subscription,
        user: user,
        paddle_subscription_id: "sub_noop_update",
        status: "active",
        tier: "pro"
      )

      topic = "user_socket:#{user.id}"
      EngramWeb.Endpoint.subscribe(topic)

      event = %{
        "event_type" => "subscription.updated",
        "data" => %{
          "id" => "sub_noop_update",
          "status" => "active",
          "customer_id" => "ctm_x",
          "items" => [%{"price" => %{"id" => "pri_pro_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-08-01T00:00:00Z"}
        }
      }

      assert {:ok, _} = Billing.upsert_from_paddle_event(event)

      refute_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}, 50
    end
  end

  describe "subscription memoization" do
    test "get_subscription/1 reuses a preloaded :subscription assoc without querying" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      user = Repo.preload(user, :subscription, skip_tenant_check: true)

      {result, queries} = with_subscription_query_count(fn -> Billing.get_subscription(user) end)

      assert %Subscription{tier: "pro"} = result
      assert queries == 0
    end

    test "get_subscription/1 returns nil from a preloaded-but-empty assoc without querying" do
      user = insert(:user) |> Repo.preload(:subscription, skip_tenant_check: true)

      {result, queries} = with_subscription_query_count(fn -> Billing.get_subscription(user) end)

      assert result == nil
      assert queries == 0
    end

    test "tier/1 reuses a preloaded subscription (zero extra queries)" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      user = Repo.preload(user, :subscription, skip_tenant_check: true)

      {_, queries} =
        with_subscription_query_count(fn ->
          assert Billing.tier(user) == :pro
        end)

      assert queries == 0
    end

    test "active?/1 issues zero queries (suspension-only, no subscription read)" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")

      {_, queries} = with_subscription_query_count(fn -> assert Billing.active?(user) end)

      assert queries == 0
    end

    test "get_subscription/1 still queries when the assoc is not loaded" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")

      {result, queries} = with_subscription_query_count(fn -> Billing.get_subscription(user) end)

      assert %Subscription{} = result
      assert queries == 1
    end
  end

  describe "user override caching" do
    alias Engram.Billing.OverrideCache

    setup do
      on_exit(fn -> OverrideCache.evict_all() end)
      %{user: insert(:user)}
    end

    test "caches an override hit after the first lookup", %{user: user} do
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 9})

      {first, q1} =
        with_query_count("user_limit_overrides", fn ->
          Billing.effective_limit(user, :vaults_cap)
        end)

      assert first == 9
      assert q1 == 1

      {second, q2} =
        with_query_count("user_limit_overrides", fn ->
          Billing.effective_limit(user, :vaults_cap)
        end)

      assert second == 9
      assert q2 == 0
    end

    test "caches the miss — the common case is no override row", %{user: user} do
      {_, q1} =
        with_query_count("user_limit_overrides", fn ->
          Billing.effective_limit(user, :vaults_cap)
        end)

      assert q1 == 1

      {_, q2} =
        with_query_count("user_limit_overrides", fn ->
          Billing.effective_limit(user, :vaults_cap)
        end)

      assert q2 == 0
    end

    test "evict/1 makes a newly granted override visible immediately", %{user: user} do
      default = Billing.effective_limit(user, :vaults_cap)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 33})

      # The miss is cached — stale default until evicted (or TTL).
      assert Billing.effective_limit(user, :vaults_cap) == default

      :ok = OverrideCache.evict(user.id)
      assert Billing.effective_limit(user, :vaults_cap) == 33
    end
  end

  defp with_subscription_query_count(fun), do: with_query_count("subscriptions", fun)

  # Counts Repo queries against `source` emitted while `fun` runs. Telemetry
  # handlers run synchronously in the process that emitted the query, so we
  # scope counting to this test's pid — otherwise concurrent async tests
  # (running in their own processes) leak into the count.
  defp with_query_count(source, fun) do
    # Cold request caches, stated: these counts assume no cached user /
    # subscription / vaults (the file is async: false, so nothing clears or
    # fills them concurrently).
    Engram.DataCase.clear_request_caches()
    test_pid = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:engram, :repo, :query],
      fn _event, _measurements, %{source: src}, _config ->
        if src == source and self() == test_pid, do: Agent.update(counter, &(&1 + 1))
      end,
      nil
    )

    try do
      result = fun.()
      {result, Agent.get(counter, & &1)}
    after
      :telemetry.detach(handler_id)
      Agent.stop(counter)
    end
  end

  describe "broadcast plan payload" do
    test "carries indexed_notes_cap: nil (compat shim, uncapped) on a downgrade" do
      user = insert(:user)
      insert(:subscription, user: user, paddle_subscription_id: "sub_cap_1", status: "active")
      EngramWeb.Endpoint.subscribe("user:#{user.id}")

      # canceled drops the user to :free. Free has no search-coverage cap any
      # more, but plugins before the removal still parse the field, so it stays
      # on the wire as nil (uncapped) until the contract PR.
      event = %{
        "event_type" => "subscription.canceled",
        "data" => %{
          "id" => "sub_cap_1",
          "status" => "canceled",
          "customer_id" => "ctm_cap_1",
          "items" => [%{"price" => %{"id" => "pri_starter_monthly_test"}}],
          "current_billing_period" => %{"ends_at" => "2026-07-01T00:00:00Z"}
        }
      }

      assert {:ok, _sub} = Billing.upsert_from_paddle_event(event)

      assert_receive %Phoenix.Socket.Broadcast{event: "subscription_activated", payload: payload}

      assert Map.has_key?(payload, :indexed_notes_cap)

      reloaded = Engram.Accounts.get_user(user.id)
      assert payload.indexed_notes_cap == Engram.Billing.plan_state(reloaded).indexed_notes_cap
      assert payload.indexed_notes_cap == nil
    end
  end
end
