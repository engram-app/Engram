defmodule EngramWeb.BillingController do
  use EngramWeb, :controller

  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Billing
  alias Engram.Billing.Subscriptions
  alias Engram.Connections
  alias Engram.DailyBudget
  alias Engram.UsageMeters
  alias Engram.Vaults
  alias EngramWeb.Plugs.Halt

  require Logger

  def status(conn, _params) do
    json(conn, status_payload(conn.assigns.current_user))
  end

  @doc """
  `GET /api/billing/usage` — the accumulating usage limits paired with their
  CURRENT values.

  The caps were always fetchable (`/billing/status`, `Billing.capabilities/1`)
  but nothing published the other half, so "how close am I?" was unanswerable
  from any client: the first time a user learned their number was the 402 that
  refused them. There is no per-user usage counter in Prometheus or Loki
  either — this endpoint is the answer to that gap, not a convenience.

  Scope is deliberately the limits that ACCUMULATE. Per-request ceilings
  (`max_file_bytes`) and the connection cap (`obsidian_connections_cap`,
  already served by `/billing/status`) have no "used"
  to report and are not here.

  Most entries are `{used, limit}` with `limit: null` meaning uncapped,
  matching the `cap_json/1` convention the rest of this controller uses.

  `embed_bucket` is `{available, capacity, refill_per_day, full_at}` (or null
  when the user has no bucket), for the same reason as below: it refills.

  The two daily meters (`ai_searches`, `interactions`) read the counter that
  refuses the call (`Engram.DailyBudget`) and spend nothing. `resets_at` is the
  next 00:00 UTC; everything is null when unlimited.

  Advisory only. `Billing.check_limit/3` and the plugs remain the authority —
  a client must not gate on this, and a stale read here can never grant
  anything.

  `?fields=notes` answers `tier` and `usage.notes` alone, in constant time: a
  full account's plugin asks it every 10 minutes whether notes fit again. Any
  other `fields` value is ignored and gets the full answer, which is also what
  a server older than the parameter sends.
  """
  def usage(conn, %{"fields" => "notes"}) do
    user = conn.assigns.current_user

    json(conn, %{
      tier: to_string(Billing.tier(user)),
      usage: %{notes: notes_usage(user, UsageMeters.snapshot(user.id))}
    })
  end

  def usage(conn, _params) do
    user = conn.assigns.current_user
    meters = UsageMeters.snapshot(user.id)

    json(conn, %{
      tier: to_string(Billing.tier(user)),
      usage:
        %{
          notes: notes_usage(user, meters),
          vaults: used_limit(Vaults.count_for(user), Billing.cap(user, :vaults_cap)),
          attachment_bytes:
            used_limit(
              storage_used_bytes(user),
              Billing.cap(user, :attachment_bytes_cap)
            ),
          # COMPAT SHIM: the lifetime cap is gone (Free has the refilling
          # `embed_bucket` below), so this is a plain counter with no limit.
          lifetime_embed_tokens: used_limit(meters.lifetime_embed_tokens, nil),
          embed_bucket: embed_bucket(user),
          # COMPAT SHIM, remove in a later contract PR. Plugins from before the
          # search-coverage cap removal render a "Notes searchable" row from
          # this; `limit: nil` (uncapped) hides it there. Every stored note is
          # searchable, so `used` is the stored count.
          indexed_notes: %{used: meters.notes, limit: nil},
          ai_searches: ai_searches(user),
          # `interactions_per_day`: MCP tool calls and API-key REST.
          interactions: DailyBudget.usage(user, :interactions_per_day)
        }
        |> Map.merge(index_budget_usage(user))
    })
  end

  # `used` stays nil: shipped plugins (`plan-usage.ts`) render a filled one as
  # "3 per day / 50 per day". Clients that show the count read `remaining`.
  defp ai_searches(user) do
    %{used: used, limit: limit} = meter = DailyBudget.usage(user, :ai_searches_per_day)
    Map.merge(meter, %{used: nil, remaining: limit && limit - used})
  end

  # The index budget (review H3, "no invisible limits"): the account's search
  # points against `index_points_cap`, and how many notes are on keyword-only
  # search (the floor tier). Two counts over the user's own rows (indexed on
  # `user_id`, at most `index_points_cap` chunks); the SPA calls this once per
  # 60s staleTime window, so it is not cached.
  defp index_budget_usage(user) do
    %{
      index_points:
        used_limit(Engram.Indexing.point_count(user.id), Billing.cap(user, :index_points_cap)),
      floor_notes: Engram.Indexing.floor_note_count(user.id)
    }
  end

  # The one builder of `usage.notes`, for the full and the narrow answer.
  # `meters.notes` is the maintained `usage_meters.notes_count`, not a count.
  defp notes_usage(user, meters), do: used_limit(meters.notes, Billing.cap(user, :notes_cap))

  defp used_limit(used, limit), do: %{used: used, limit: cap_json(limit)}

  # Free's refilling embed budget, so the limit is never invisible: what is
  # left, how fast it comes back, when it is full again (nil = full now), how
  # many notes wait on it keyword-only, and when they will all fit
  # (`parked_ready_at`, nil = on the next sweep). nil for a user with no bucket
  # (paid, self-host, a -1 override). A 0 override is a bucket too: an empty
  # one, which must still be shown.
  defp embed_bucket(user) do
    case Billing.cap(user, :embed_token_bucket) do
      cap when is_integer(cap) and cap >= 0 ->
        now = DateTime.utc_now()
        available = UsageMeters.bucket_available(user.id, cap)
        {parked, need} = parked_notes(user)

        %{
          available: available,
          capacity: cap,
          refill_per_day: div(cap * 86_400, UsageMeters.bucket_refill_seconds()),
          full_at: UsageMeters.bucket_full_at(available, cap, now),
          parked_notes: parked,
          parked_ready_at:
            if(parked > 0, do: UsageMeters.bucket_ready_at(available, need, cap, now))
        }

      _ ->
        nil
    end
  end

  # Tenant-scoped: `notes` is under FORCE RLS. Not the notes the system parked:
  # they wait on our daily re-verify, so the bucket's refill gives no date.
  defp parked_notes(user) do
    Engram.Repo.with_tenant!(user.id, fn ->
      Engram.Repo.one(
        from(n in Engram.Notes.Note,
          where: n.kind == "note" and is_nil(n.deleted_at) and n.embed_budget_parked == true,
          where: ^dynamic(not (^Engram.EmbedAllowance.system_park())),
          select: {count(n.id), type(coalesce(sum(n.embed_budget_need), 0), :integer)}
        )
      )
    end)
  end

  # Strict match, deliberately. `storage_usage/1` only fails on a DB error, and
  # reporting `used: 0` there would tell the user they have their whole quota
  # free — an over-optimistic fabrication on the one axis where being wrong
  # costs them an upload. A 500 is honest. Same shape as
  # `Attachments.validate_storage_cap/3`, which matches strictly for the same
  # reason.
  defp storage_used_bytes(user) do
    {:ok, %{used_bytes: n}} = Attachments.storage_usage(user)
    n
  end

  @doc """
  Builds the `GET /api/billing/status` JSON map for a user. Public so the
  consolidated `GET /api/bootstrap` endpoint serves the identical shape. Holds
  the *volatile* slice (live trial countdown, connection counts, swap cooldown)
  — the stable capability matrix is served separately via `Billing.capabilities/1`.
  """
  def status_payload(user) do
    sub = Billing.get_subscription(user)

    %{
      tier: to_string(Billing.tier(user)),
      active: Billing.paid?(user),
      trial_days_remaining: Billing.trial_days_remaining(user),
      subscription:
        if sub do
          %{
            status: sub.status,
            tier: sub.tier,
            current_period_end: sub.current_period_end
          }
        end,
      caps: %{
        obsidian_connections: cap_json(Billing.cap(user, :obsidian_connections_cap)),
        vaults: cap_json(Billing.cap(user, :vaults_cap))
      },
      # Bundled into /billing/status so the proactive cap UI on /link and
      # /oauth/consent only needs ONE fetch to decide whether to render the
      # disconnect panel vs the normal flow.
      current_connections: %{
        obsidian: Connections.count_active(user.id, :obsidian)
      },
      # Free-tier swap cooldown: hours remaining until the user is allowed
      # to revoke + add another obsidian device family. `nil` when no
      # cooldown is in effect (no recent revoke, cooldown disabled, or
      # window already elapsed). Lets /link render a cooldown-specific
      # banner + disable Authorize BEFORE the user trips the 402.
      device_swap_cooldown_remaining_hours: swap_cooldown_remaining(user)
    }
  end

  # Mirrors `EnforceDeviceCap.remaining_cooldown_hours/2`: computed from
  # the most recent obsidian device revoke + the user's effective
  # `device_swap_cooldown_hours`. Returns the hour count (rounded UP) when
  # the user is still inside the window, else `nil`.
  defp swap_cooldown_remaining(user) do
    cooldown_hours = Billing.cap(user, :device_swap_cooldown_hours)

    case Connections.most_recent_device_revoke(user.id) do
      %DateTime{} = revoked_at when is_integer(cooldown_hours) and cooldown_hours > 0 ->
        elapsed_seconds = DateTime.diff(DateTime.utc_now(), revoked_at, :second)
        window_seconds = cooldown_hours * 3600

        if elapsed_seconds < window_seconds do
          # Round up so a sub-hour remainder still surfaces as ≥ 1.
          div(window_seconds - elapsed_seconds + 3599, 3600)
        end

      _ ->
        nil
    end
  end

  @doc """
  Returns the public configuration the frontend needs to open the Paddle.js
  overlay. `custom_data` carries the user id and a server signature over it,
  which the webhook verifies before binding a new subscription to the user.
  """
  def config(conn, _params) do
    user = conn.assigns.current_user
    customer_id = Billing.paddle_customer_id(user)

    json(
      conn,
      Map.merge(paddle_client_config(), %{
        price_ids: %{
          starter: %{
            monthly: Application.get_env(:engram, :paddle_starter_monthly_price_id),
            annual: Application.get_env(:engram, :paddle_starter_annual_price_id)
          },
          pro: %{
            monthly: Application.get_env(:engram, :paddle_pro_monthly_price_id),
            annual: Application.get_env(:engram, :paddle_pro_annual_price_id)
          }
        },
        customer_email: user.email,
        customer_id: customer_id,
        retain_customer_id: Billing.retain_customer_id(customer_id),
        custom_data: Engram.Billing.CheckoutBinding.custom_data(user.id),
        vaults_cap: cap_json(Billing.cap(user, :vaults_cap))
      })
    )
  end

  @doc """
  Public Paddle.js boot config (client-side token + environment) for the
  logged-out `/pay` page. 404 when billing is off (self-host).

  `/pay` names its `transaction_id`, and gets no token for a checkout that
  would start a second subscription (`Billing.check_payment_link/1`): Paddle.js
  opens the link's transaction as soon as it boots.
  """
  def paddle_client(conn, %{"transaction_id" => transaction_id}) do
    with_billing(conn, fn ->
      case Billing.check_payment_link(transaction_id) do
        :ok ->
          json(conn, paddle_client_config())

        {:error, :invalid_id} ->
          conn |> put_status(400) |> json(%{error: "invalid transaction id"})

        {:error, :subscription_exists} ->
          conn |> put_status(409) |> json(%{error: "subscription_exists"})

        # No `retry-after`: the web client would wait it out behind the loading
        # view. The page says to try again in a moment instead.
        {:error, {:rate_limited, _retry_after_ms}} ->
          Halt.json(conn, 429, %{error: "rate_limited"})

        {:error, reason} ->
          paddle_error(conn, reason)
      end
    end)
  end

  def paddle_client(conn, _params) do
    with_billing(conn, fn -> json(conn, paddle_client_config()) end)
  end

  defp paddle_client_config do
    %{
      client_token: Application.get_env(:engram, :paddle_client_token),
      environment: Application.get_env(:engram, :paddle_env, "sandbox")
    }
  end

  # `Billing.cap/2` has already collapsed every "no cap" spelling to nil; the
  # frontend reads null as no cap, so nil passes straight through. The only
  # thing left here is the WIRE's failure direction: a malformed override (a
  # non-integer value) renders as no cap rather than 500ing the endpoint.
  # `Billing.cap/2` deliberately does the opposite and hands garbage to the
  # caller as a ceiling, because on the gate side failing closed is correct.
  defp cap_json(limit) when is_integer(limit), do: limit
  defp cap_json(_), do: nil

  @doc """
  Customer-portal redirect. `action=update_payment` returns that
  per-subscription deep link; anything else (including `action=cancel`)
  returns the overview URL. Cancels go through the in-app dialog, which asks
  for a reason (`Billing.portal_action_url/2`).
  """
  def customer_portal(conn, params) do
    with_billing(conn, fn ->
      user = conn.assigns.current_user

      result =
        case params["action"] do
          nil -> Billing.create_portal_session(user)
          action -> Billing.portal_action_url(user, action)
        end

      respond_with_url(conn, result)
    end)
  end

  @doc "Live subscription detail (next bill, billing cycle, scheduled change)."
  def subscription_detail(conn, _params) do
    with_billing(conn, fn ->
      case Billing.subscription_detail(conn.assigns.current_user) do
        {:ok, detail} -> json(conn, detail)
        {:error, :no_subscription} -> not_found(conn, "no subscription")
        {:error, reason} -> paddle_error(conn, reason)
      end
    end)
  end

  @doc "Transaction history plus the card behind the latest card payment."
  def transactions(conn, _params) do
    with_billing(conn, fn ->
      case Billing.billing_history(conn.assigns.current_user) do
        {:ok, history} -> json(conn, history)
        {:error, :no_subscription} -> not_found(conn, "no subscription")
        {:error, reason} -> paddle_error(conn, reason)
      end
    end)
  end

  @doc """
  `GET /api/billing/checkout-transactions/:id`: the Paddle status of a
  checkout the caller opened. Only the status: no amounts, no PII.
  """
  def checkout_transaction(conn, %{"id" => transaction_id}) do
    with_billing(conn, fn ->
      case Billing.checkout_transaction_status(conn.assigns.current_user, transaction_id) do
        {:ok, status} ->
          json(conn, %{status: status})

        {:error, :invalid_id} ->
          conn |> put_status(400) |> json(%{error: "invalid transaction id"})

        {:error, :not_found} ->
          not_found(conn, "transaction not found")

        {:error, {:rate_limited, retry_after_ms}} ->
          Halt.rate_limited(conn, retry_after_ms)

        {:error, reason} ->
          paddle_error(conn, reason)
      end
    end)
  end

  @doc "Mint the hosted invoice URL for one of the user's own transactions."
  def transaction_invoice(conn, %{"id" => transaction_id}) do
    with_billing(conn, fn ->
      case Billing.transaction_invoice_url(conn.assigns.current_user, transaction_id) do
        {:ok, url} -> json(conn, %{url: url})
        {:error, :no_subscription} -> not_found(conn, "no subscription")
        {:error, :not_found} -> not_found(conn, "transaction not found")
        # $0 transactions (every trial start) have no Paddle invoice. Not a
        # provider failure: the HTTP client already logged the Paddle 404 at
        # warning, below the billing-error page alert's severity filter.
        {:error, :no_invoice} -> not_found(conn, "no invoice for this transaction")
        {:error, reason} -> paddle_error(conn, reason)
      end
    end)
  end

  @doc """
  Cancel the user's subscription at the end of the current billing period.

  Maps the `Subscriptions.cancel/2` result to:
    * 202 — Paddle accepted, scheduled-change is in flight; webhook will
      mirror it back into our DB
    * 422 `no_active_subscription` — user has no Paddle subscription id
    * 422 `paddle_rejected` — Paddle returned 4xx (user-caused, e.g. sub
      already canceled or replaced). `paddle_status` in body.
    * 502 `paddle_upstream_error` — Paddle returned 5xx
    * 503 `paddle_unavailable` — transport failure (no HTTP response)
  """
  def cancel_subscription(conn, _params) do
    with_billing(conn, fn ->
      conn.assigns.current_user
      |> Subscriptions.cancel()
      |> respond_paddle(conn, ok_status: 202)
    end)
  end

  @doc "Resume a subscription Paddle paused after payment recovery ran out."
  def resume_subscription(conn, _params) do
    with_billing(conn, fn ->
      case Subscriptions.resume(conn.assigns.current_user) do
        {:error, :not_paused} -> conn |> put_status(422) |> json(%{error: "not_paused"})
        result -> respond_paddle(result, conn, ok_status: 202)
      end
    end)
  end

  @doc "Reverse a scheduled cancel before its effective date."
  def reverse_cancel(conn, _params) do
    with_billing(conn, fn ->
      conn.assigns.current_user
      |> Subscriptions.reverse_cancel()
      |> respond_paddle(conn, ok_status: 202)
    end)
  end

  @doc """
  Preview the proration shape of a plan change. Read-only; safe to call as
  the user picks a target plan.
  """
  def plan_change_preview(conn, %{"target_price_id" => price_id}) when is_binary(price_id) do
    with_billing(conn, fn ->
      if valid_catalog_price_id?(price_id) do
        conn.assigns.current_user
        |> Subscriptions.preview_plan_change(price_id)
        |> respond_paddle(conn, ok_status: 200)
      else
        conn |> put_status(422) |> json(%{error: "invalid_price_id"})
      end
    end)
  end

  def plan_change_preview(conn, _params) do
    conn |> put_status(422) |> json(%{error: "target_price_id required"})
  end

  @doc "Commit a plan change after the user confirmed the inline preview."
  def plan_change_confirm(conn, %{"target_price_id" => price_id}) when is_binary(price_id) do
    with_billing(conn, fn ->
      if valid_catalog_price_id?(price_id) do
        conn.assigns.current_user
        |> Subscriptions.confirm_plan_change(price_id)
        |> respond_paddle(conn, ok_status: 202)
      else
        conn |> put_status(422) |> json(%{error: "invalid_price_id"})
      end
    end)
  end

  def plan_change_confirm(conn, _params) do
    conn |> put_status(422) |> json(%{error: "target_price_id required"})
  end

  # Single response mapper for the four user-initiated subscription actions.
  # Distinguishes Paddle 4xx (user-caused) from 5xx (upstream outage) from
  # transport failure (`:paddle_unavailable`) so log dashboards and support
  # can triage without re-parsing strings — and so the frontend can show a
  # 'try again' message for 5xx but a 'this won't work' message for 4xx.
  defp respond_paddle({:ok, data}, conn, opts) do
    conn |> put_status(Keyword.fetch!(opts, :ok_status)) |> json(data)
  end

  defp respond_paddle({:error, :no_active_subscription}, conn, _opts) do
    conn |> put_status(422) |> json(%{error: "no_active_subscription"})
  end

  defp respond_paddle({:error, {:paddle_error, status, body}}, conn, _opts)
       when status >= 400 and status < 500 do
    conn
    |> put_status(422)
    |> json(paddle_error_payload("paddle_rejected", status, body))
  end

  defp respond_paddle({:error, {:paddle_error, status, body}}, conn, _opts) do
    conn
    |> put_status(502)
    |> json(paddle_error_payload("paddle_upstream_error", status, body))
  end

  defp respond_paddle({:error, :paddle_unavailable}, conn, _opts) do
    conn |> put_status(503) |> json(%{error: "paddle_unavailable"})
  end

  # Paddle errors come back as `%{"error" => %{"code" => ..., "detail" => ...,
  # "documentation_url" => ...}}`. Surface the code + detail in our API
  # response so the user can see WHY Paddle rejected the request without
  # SSH-ing to the backend. Fall back to bare status if the body shape
  # doesn't match — older Paddle endpoints sometimes return plain text.
  defp paddle_error_payload(error, status, body) do
    base = %{error: error, paddle_status: status}

    case body do
      %{"error" => %{"code" => code} = err} when is_binary(code) ->
        base
        |> Map.put(:paddle_code, code)
        |> maybe_put(:paddle_detail, Map.get(err, "detail"))

      _ ->
        base
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value) when is_binary(value), do: Map.put(map, key, value)
  defp maybe_put(map, _key, _other), do: map

  # Allow-list: only the 4 catalog price IDs surfaced by /billing/config are
  # valid plan-change targets. Without this guard a caller could submit an
  # arbitrary Paddle price (sibling product, archived $0, deprecated tier) and
  # Paddle might accept the swap, letting users escape the catalog.
  defp valid_catalog_price_id?(price_id) do
    catalog =
      [
        Application.get_env(:engram, :paddle_starter_monthly_price_id),
        Application.get_env(:engram, :paddle_starter_annual_price_id),
        Application.get_env(:engram, :paddle_pro_monthly_price_id),
        Application.get_env(:engram, :paddle_pro_annual_price_id)
      ]
      |> Enum.filter(&is_binary/1)

    price_id in catalog
  end

  @doc "Mint a transaction id for the in-app Paddle.js payment-method overlay."
  def payment_update_transaction(conn, _params) do
    with_billing(conn, fn ->
      case Billing.update_payment_transaction(conn.assigns.current_user) do
        {:ok, transaction_id} -> json(conn, %{transaction_id: transaction_id})
        {:error, :no_subscription} -> not_found(conn, "no subscription")
        {:error, reason} -> paddle_error(conn, reason)
      end
    end)
  end

  # Self-host (billing_enabled=false) never reaches Paddle: the page is hidden
  # client-side, but gate here too so a direct request 404s instead of erroring.
  defp with_billing(conn, fun) do
    if Application.get_env(:engram, :billing_enabled, false) == true do
      fun.()
    else
      not_found(conn, "billing disabled")
    end
  end

  defp respond_with_url(conn, {:ok, url}), do: json(conn, %{url: url})
  defp respond_with_url(conn, {:error, :no_subscription}), do: not_found(conn, "no subscription")
  defp respond_with_url(conn, {:error, reason}), do: paddle_error(conn, reason)

  defp not_found(conn, message), do: conn |> put_status(404) |> json(%{error: message})

  defp paddle_error(conn, reason) do
    Logger.error(
      "Paddle billing error",
      Engram.Logger.Metadata.with_category(:error, :billing, reason_label: inspect(reason))
    )

    conn |> put_status(502) |> json(%{error: "payment provider error"})
  end
end
