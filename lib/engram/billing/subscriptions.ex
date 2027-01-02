defmodule Engram.Billing.Subscriptions do
  @moduledoc """
  User-initiated subscription operations on top of `Engram.Paddle.Client`.

  Distinct from `Engram.Billing` (which exposes read-side helpers like
  `get_subscription/1`, `tier/1`, `active?/1`) and from
  `Engram.Accounts.Lifecycle` (which cancels Paddle as a side-effect of
  account deletion using `effective_from: :immediately`). This module is
  for explicit user actions on their own subscription — the `/api/billing`
  cancel/update endpoints route here.

  User actions carry a deterministic `idempotency_key` so retries (network
  blips, user re-clicks) cannot double-cancel; the calls that go without one
  say why.
  """

  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Billing.Subscription
  alias Engram.Logger.Metadata
  alias Engram.Paddle.Amount
  alias Engram.Paddle.Client

  require Logger

  @doc """
  Cancel the user's Paddle subscription.

  Defaults to `:next_billing_period` so the user keeps service through the
  end of the current paid period — the user-facing cancel flow. Pass
  `:immediately` only when the caller has its own reason to terminate now
  (rare in user-initiated paths; account hard-delete has its own helper).

  Returns:
    * `{:ok, paddle_data}` — Paddle accepted the cancel; payload is the
      decoded Paddle subscription. Webhook-driven sync (`PaddleWebhook`)
      mirrors the resulting state into our DB; callers don't need to write
      anything here.
    * `{:error, :no_active_subscription}` — no `paddle_subscription_id` on
      file. Self-host users + users who have never paid land here.
    * `{:error, {:paddle_error, status, body}}` — Paddle returned a
      non-2xx response. Status preserved so the controller can map 4xx
      (user-caused, e.g. swapping to the current price) to 422 and 5xx
      (Paddle outage) to 502 distinctly. `body` is Paddle's decoded
      error envelope (`%{"error" => %{"code" => ..., "detail" => ...}}`);
      preserved so the controller can surface Paddle's own error code in
      the API response — without it, "422 paddle_rejected" gave no clue
      what was actually wrong.
    * `{:error, :paddle_unavailable}` — transport failure (Req error,
      timeout, DNS, etc. — no HTTP response). Surface as 503.
  """
  @spec cancel(User.t(), :immediately | :next_billing_period) ::
          {:ok, map()}
          | {:error,
             :no_active_subscription
             | :paddle_unavailable
             | {:paddle_error, integer(), map()}}
  def cancel(user, effective_from \\ :next_billing_period)
      when effective_from in [:immediately, :next_billing_period] do
    case Billing.get_subscription(user) do
      %Subscription{paddle_subscription_id: sub_id} when is_binary(sub_id) ->
        do_cancel(user, sub_id, effective_from)

      _ ->
        {:error, :no_active_subscription}
    end
  end

  defp do_cancel(user, sub_id, effective_from) do
    Client.impl().cancel_subscription(sub_id, effective_from,
      idempotency_key: idempotency_key(:cancel, user, sub_id, effective_from)
    )
    |> normalize_paddle_result()
  end

  @doc """
  End the subscription now, for a refund or chargeback, even when a scheduled
  change (a cancel at period end) locks it.

  Paddle documents that an immediate cancel replaces a scheduled change, and
  lists `subscription_locked_pending_changes` for a second cancel at period
  end. So the lock should not come back here. #2220 reports that it did, so
  clearing the change and canceling once more stays as a fallback, not proven
  against Paddle.

  When that second cancel fails, the period-end cancel is scheduled again, or
  the refunded customer would be charged at renewal. The error returned is
  then the cancel's own. `:period_end_cancel_failed` means nothing stops the
  renewal: the caller must retry.
  """
  @spec cancel_now(User.t()) ::
          {:ok, map()}
          | {:error,
             :no_active_subscription
             | :paddle_unavailable
             | :period_end_cancel_failed
             | {:paddle_error, integer(), map()}}
  def cancel_now(user) do
    case cancel(user, :immediately) do
      {:error,
       {:paddle_error, _, %{"error" => %{"code" => "subscription_locked_pending_changes"}}}} ->
        clear_and_cancel(user)

      result ->
        result
    end
  end

  # Any error puts the schedule back, a failed clear too: a timeout can have
  # removed it.
  defp clear_and_cancel(user) do
    with {:ok, _} <- clear_scheduled_change(user),
         {:ok, canceled} <- with_active_sub(user, &cancel_unkeyed(&1, :immediately)) do
      {:ok, canceled}
    else
      {:error, _} = error -> with :ok <- schedule_cancel(user), do: error
    end
  end

  # Codes that mean the renewal is already stopped: something is scheduled, or
  # the subscription has ended.
  @renewal_stopped ~w(subscription_locked_pending_changes subscription_is_canceled_action_invalid)

  @doc """
  Make sure a refunded subscription ends at period end when Paddle will not
  end it now. `:ok` when the cancel is scheduled or nothing is left to stop.
  A failure is logged at error for a human.
  """
  @spec schedule_cancel(User.t()) :: :ok | {:error, :period_end_cancel_failed}
  def schedule_cancel(user) do
    case with_active_sub(user, &cancel_unkeyed(&1, :next_billing_period)) do
      {:ok, _} ->
        :ok

      {:error, {:paddle_error, _, %{"error" => %{"code" => code}}}}
      when code in @renewal_stopped ->
        :ok

      {:error, reason} ->
        Logger.error(
          "paddle_period_end_cancel_failed",
          Metadata.with_category(:error, :billing,
            user_id: user.id,
            reason: inspect(reason)
          )
        )

        {:error, :period_end_cancel_failed}
    end
  end

  # No idempotency key: `cancel/2`'s key already answered the lock error, and a
  # webhook redelivered days later must reach Paddle again. Repeating a call is
  # harmless: clearing nothing is a no-op, and Paddle refuses to cancel a
  # canceled subscription.
  defp cancel_unkeyed(sub_id, effective_from),
    do: Client.impl().cancel_subscription(sub_id, effective_from, [])

  # `opts` builds the extra request options from the subscription id.
  defp clear_scheduled_change(user, opts \\ fn _sub_id -> [] end) do
    with_active_sub(user, fn sub_id ->
      Client.impl().update_subscription(sub_id, [], [scheduled_change: nil] ++ opts.(sub_id))
    end)
  end

  # Paddle HTTP layer returns `{:error, {:paddle_error, status, body}}`
  # for non-2xx responses and `{:error, transport_reason}` for connection
  # failures. Preserve status + body for the controller; collapse
  # transport errors to a single `:paddle_unavailable` since callers
  # can't act on transport detail.
  #
  # The 2-tuple `{:paddle_error, status}` clause is back-compat for older
  # test mocks (BillingTest predates the body bubble-up); maps to
  # 3-tuple with empty body so downstream code only matches one shape.
  defp normalize_paddle_result({:ok, data}), do: {:ok, data}

  defp normalize_paddle_result({:error, {:paddle_error, status, body}}),
    do: {:error, {:paddle_error, status, body}}

  defp normalize_paddle_result({:error, {:paddle_error, status}}),
    do: {:error, {:paddle_error, status, %{}}}

  defp normalize_paddle_result({:error, _transport_reason}),
    do: {:error, :paddle_unavailable}

  # Idempotency keys MUST be deterministic per logical request — Paddle's
  # `Paddle-IK` header is the dedup signal for retries (network blip, React
  # Query auto-retry, user double-click). A counter or timestamp produces a
  # fresh key every call, defeating dedup; Paddle then accepts both calls as
  # distinct requests and we double-cancel / double-charge.
  #
  # phash2 of (verb, user_id, sub_id, target_state) is stable across BEAM
  # restarts and process boundaries while still varying per distinct logical
  # action — switching cadence later mints a different key (target_state
  # changes), so legitimate re-tries collapse but legitimate re-cancels don't.
  defp idempotency_key(verb, user, sub_id, target_state) do
    hash = :erlang.phash2({verb, user.id, sub_id, target_state})
    "#{verb}-#{user.id}-#{sub_id}-#{hash}"
  end

  @doc """
  Preview a plan change without committing.

  Paddle proration mode is `prorated_immediately`. Read-only on Paddle's side.

  The preview is what the inline panel renders, in cents:
  `immediate_charge_or_credit` (positive is charged to the card today, negative
  is credited to the Paddle balance, 0 when the balance covers it), `new_total`
  (the next bill) and `next_billed_at`. A Paddle reply without those amounts is
  `:paddle_unavailable`, so the panel never shows a made-up amount.

  Returns `{:ok, preview}` or `{:error, :no_active_subscription | :paddle_unavailable}`.
  """
  @spec preview_plan_change(User.t(), String.t()) ::
          {:ok, map()}
          | {:error,
             :no_active_subscription
             | :paddle_unavailable
             | {:paddle_error, integer(), map()}}
  def preview_plan_change(user, new_price_id) when is_binary(new_price_id) do
    result =
      with_active_sub(user, fn sub_id ->
        Client.impl().preview_subscription_update(
          sub_id,
          [%{price_id: new_price_id, quantity: 1}],
          proration_billing_mode: "prorated_immediately"
        )
      end)

    with {:ok, data} <- result, do: plan_change_preview(data)
  end

  defp plan_change_preview(data) do
    with %{
           "next_billed_at" => next_billed_at,
           "next_transaction" => next,
           "immediate_transaction" => immediate
         }
         when is_binary(next_billed_at) <- data,
         {:ok, new_total} <- total_cents(next, "grand_total"),
         {:ok, today} <- due_today(immediate) do
      {:ok,
       %{
         immediate_charge_or_credit: today,
         new_total: new_total,
         next_billed_at: next_billed_at
       }}
    else
      # Never log the reply itself: it carries customer data.
      _ ->
        Logger.error("paddle_preview_unreadable", Metadata.with_category(:error, :billing))
        {:error, :paddle_unavailable}
    end
  end

  # `grand_total` is what the card pays after any balance is used. A downgrade
  # has a `grand_total` of 0 and puts the difference in `credit_to_balance`.
  # Paddle sends `null` when nothing is billed now.
  defp due_today(nil), do: {:ok, 0}

  defp due_today(transaction) do
    with {:ok, charged} <- total_cents(transaction, "grand_total"),
         {:ok, credited} <- total_cents(transaction, "credit_to_balance") do
      {:ok, charged - credited}
    end
  end

  defp total_cents(%{"details" => %{"totals" => %{} = totals}}, key),
    do: Amount.parse(totals[key])

  defp total_cents(_transaction, _key), do: :error

  @doc """
  Commit a plan change.

  Idempotency key prevents double-apply on retry. Webhook mirror reflects
  the new plan into our DB; callers don't write here.

  Returns `{:ok, paddle_data}` or `{:error, :no_active_subscription | :paddle_unavailable}`.
  """
  @spec confirm_plan_change(User.t(), String.t()) ::
          {:ok, map()}
          | {:error,
             :no_active_subscription
             | :paddle_unavailable
             | {:paddle_error, integer(), map()}}
  def confirm_plan_change(user, new_price_id) when is_binary(new_price_id) do
    with_active_sub(user, fn sub_id ->
      Client.impl().update_subscription(
        sub_id,
        [%{price_id: new_price_id, quantity: 1}],
        idempotency_key: idempotency_key(:plan_change, user, sub_id, new_price_id),
        proration_billing_mode: "prorated_immediately"
      )
    end)
  end

  @doc """
  Reverse a scheduled cancel by clearing Paddle's `scheduled_change`.

  Patches the subscription with `scheduled_change: nil` and no item changes.
  Returns `{:ok, paddle_data}` or `{:error, :no_active_subscription | :paddle_unavailable}`.
  """
  @spec reverse_cancel(User.t()) ::
          {:ok, map()}
          | {:error,
             :no_active_subscription
             | :paddle_unavailable
             | {:paddle_error, integer(), map()}}
  def reverse_cancel(user) do
    result =
      clear_scheduled_change(
        user,
        &[idempotency_key: idempotency_key(:reverse_cancel, user, &1, :clear)]
      )

    # Ends the cancel episode, so the reason given for it is not counted for
    # a later cancel (`Engram.Feedback.record_missing_cancel_reason/4`).
    with {:ok, _} <- result do
      :ok = track_reversal(user)
      result
    end
  end

  # Same props as the other `subscription_changed` kinds. The row can be gone
  # by now (account delete racing the undo): nothing to record then.
  defp track_reversal(user) do
    case Billing.get_subscription(user) do
      %Subscription{} = sub ->
        Engram.Analytics.track(user, "subscription_changed", %{
          kind: "cancel_reversed",
          from_tier: sub.tier,
          to_tier: sub.tier,
          status: sub.status
        })

      nil ->
        :ok
    end
  end

  @doc """
  Resume the user's paused subscription (payment recovery ran out). Paddle bills
  a new period immediately, so this only runs for a row we know is `paused`.

  No idempotency key: a retry after a declined card must reach Paddle again, and
  Paddle itself refuses to resume a subscription that is not paused. Returns
  `{:ok, paddle_data}`, `{:error, :no_active_subscription | :not_paused |
  :paddle_unavailable | {:paddle_error, status, body}}`.
  """
  @spec resume(User.t()) ::
          {:ok, map()}
          | {:error,
             :no_active_subscription
             | :not_paused
             | :paddle_unavailable
             | {:paddle_error, integer(), map()}}
  def resume(user) do
    case Billing.get_subscription(user) do
      %Subscription{status: "paused"} -> with_active_sub(user, &resume_at_paddle/1)
      %Subscription{paddle_subscription_id: id} when is_binary(id) -> {:error, :not_paused}
      _ -> {:error, :no_active_subscription}
    end
  end

  defp resume_at_paddle(sub_id), do: Client.impl().resume_subscription(sub_id)

  defp with_active_sub(user, fun) do
    case Billing.get_subscription(user) do
      %Subscription{paddle_subscription_id: sub_id} when is_binary(sub_id) ->
        sub_id |> fun.() |> normalize_paddle_result()

      _ ->
        {:error, :no_active_subscription}
    end
  end
end
