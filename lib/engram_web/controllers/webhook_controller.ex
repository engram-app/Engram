defmodule EngramWeb.WebhookController do
  use EngramWeb, :controller

  alias Engram.Auth.Clerk.Webhook, as: ClerkWebhook
  alias Engram.Billing
  alias Engram.Email.Suppression
  alias Engram.Logger.Metadata
  alias Engram.Webhooks.Idempotency, as: WebhookIdempotency
  alias Engram.Webhooks.Svix
  alias EngramWeb.Webhooks.PostHogForwarder

  require Logger

  @max_signature_age_seconds 300

  def clerk(conn, _params) do
    with {:ok, sig_header} <- get_header(conn, "svix-signature"),
         {:ok, id} <- get_header(conn, "svix-id"),
         {:ok, ts} <- get_header(conn, "svix-timestamp"),
         {:ok, payload} <- read_body_once(conn),
         :ok <- Svix.verify(id, ts, payload, sig_header, clerk_webhook_secret()) do
      event = Jason.decode!(payload)

      case WebhookIdempotency.check(:clerk, id) do
        :duplicate ->
          Logger.info("clerk_webhook_duplicate", Metadata.with_category(:info, :lifecycle, []))
          json(conn, %{status: "ok"})

        :proceed ->
          case ClerkWebhook.handle(event) do
            :ok ->
              _ = PostHogForwarder.forward_clerk_event(event)
              _ = WebhookIdempotency.mark_processed(:clerk, id)
              json(conn, %{status: "ok"})

            # Transient (the handler already logged it). Svix retries only a
            # non-2xx, and not marking the id processed lets the retry run the
            # handler again.
            {:error, _reason} ->
              conn |> put_status(500) |> json(%{status: "error"})
          end
      end
    else
      {:error, reason} ->
        conn |> put_status(400) |> json(%{error: to_string(reason)})
    end
  end

  def paddle(conn, _params) do
    with {:ok, sig_header} <- get_signature(conn),
         {:ok, payload} <- read_body_once(conn),
         :ok <- verify_signature(payload, sig_header) do
      event = Jason.decode!(payload)
      event_type = event["event_type"]
      event_id = event["event_id"]

      # Ambient request context — event_type/event_id ride along on every
      # subsequent log line. The :category is NOT set here: each call below
      # stamps its own via with_category so the formatter sees a valid atom.
      Logger.metadata(
        event_type: event_type,
        event_id: event_id
      )

      Logger.info("paddle_webhook_received", Metadata.with_category(:info, :billing, []))

      case WebhookIdempotency.check(:paddle, event_id) do
        :duplicate ->
          Logger.info("paddle_webhook_duplicate", Metadata.with_category(:info, :billing, []))
          json(conn, %{status: "ok"})

        :proceed ->
          handle_paddle_event(conn, event, event_type, event_id)
      end
    else
      {:error, reason} ->
        conn
        |> put_status(400)
        |> json(%{error: to_string(reason)})
    end
  end

  defp handle_paddle_event(conn, event, event_type, event_id) do
    response =
      :telemetry.span(
        [:engram, :paddle, :webhook],
        %{event_type: event_type, event_id: event_id},
        fn ->
          try do
            case Billing.upsert_from_paddle_event(event) do
              {:ok, result} = ok ->
                _ = PostHogForwarder.forward_paddle_event(event, result)
                {ok, %{event_type: event_type, event_id: event_id, result: :ok}}

              # An event waiting for its subscription's created is expected and
              # retried; Billing already logs it at warning.
              {:error, :awaiting_subscription_created} = err ->
                {err, %{event_type: event_type, event_id: event_id, result: :error}}

              # A first insert lost a race and its row could not be re-read
              # (#2312): retried, and Billing already logs it at warning.
              {:error, :subscription_insert_race} = err ->
                {err, %{event_type: event_type, event_id: event_id, result: :error}}

              # Billing already logged it at error with both user ids.
              {:error, :paddle_subscription_owned_by_other_user} = err ->
                {err, %{event_type: event_type, event_id: event_id, result: :error}}

              # The event's custom_data did not carry a valid server signature
              # for its user_id: nothing is bound. Error level so the billing
              # alert and Sentry surface it for a human. Ids only.
              {:error, :unverified_user_binding} = err ->
                Logger.error(
                  "paddle_webhook_unverified_user_binding",
                  Metadata.with_category(:error, :billing,
                    paddle_subscription_id: get_in(event, ["data", "id"])
                  )
                )

                {err, %{event_type: event_type, event_id: event_id, result: :error}}

              {:error, reason} = err ->
                Logger.error(
                  "paddle_webhook_handler_error",
                  Metadata.with_category(:error, :billing, reason: format_reason(reason))
                )

                {err, %{event_type: event_type, event_id: event_id, result: :error}}
            end
          rescue
            error ->
              # If upsert_from_paddle_event/1 raises (Repo down, behaviour
              # mis-wired, malformed payload that escapes pattern match):
              # log structurally with stacktrace, capture in Sentry, then
              # surface as {:error, :exception} so the :telemetry stop
              # event fires with result: :error (instead of :exception,
              # which dashboards built on stop.duration miss). Answered 500
              # below, so Paddle retries it.
              stacktrace = __STACKTRACE__

              Logger.error(
                "paddle_webhook_handler_exception",
                Metadata.with_category(:error, :billing,
                  reason: Exception.message(error),
                  kind: error.__struct__
                )
              )

              _ =
                Sentry.capture_exception(error,
                  stacktrace: stacktrace,
                  extra: %{event_type: event_type, event_id: event_id}
                )

              {{:error, :exception},
               %{event_type: event_type, event_id: event_id, result: :error}}
          end
        end
      )

    case response do
      {:ok, _} ->
        Logger.info("paddle_webhook_ok", Metadata.with_category(:info, :billing, []))
        # Mark processed only on success so a transient failure stays eligible
        # for Paddle's retry.
        _ = WebhookIdempotency.mark_processed(:paddle, event_id)
        json(conn, %{status: "ok"})

      {:error, reason} ->
        if permanent_paddle_error?(reason) do
          # Retrying the same payload can never succeed: ack so Paddle stops.
          # Not marked processed, so a dashboard replay after a fix still runs.
          json(conn, %{status: "ok"})
        else
          # Paddle retries only non-2xx (up to ~2 days). Not marked processed,
          # so the retry runs the handler again.
          conn |> put_status(500) |> json(%{status: "error"})
        end
    end
  end

  # Permanent: the payload has no (verified) owner, names a paddle id another
  # user holds, fails validation (bad status, an unknown price on a first
  # insert), or asks for a cancel Paddle rejects. The same bytes fail the same
  # way on every retry. Everything else (a raised exception, a DB error, a
  # lost insert race, an unknown reason) is treated as transient.
  defp permanent_paddle_error?(:missing_user_id), do: true
  defp permanent_paddle_error?(:unverified_user_binding), do: true
  defp permanent_paddle_error?(:paddle_subscription_owned_by_other_user), do: true
  defp permanent_paddle_error?(%Ecto.Changeset{}), do: true

  # Paddle refused our refund cancel with a non-retryable 4xx and still
  # holds the subscription live: logged at error above, for a human. Lock
  # errors never get here (Billing keeps them transient).
  defp permanent_paddle_error?({:adjustment_cancel_rejected, _status}), do: true
  defp permanent_paddle_error?(_reason), do: false

  def resend(conn, _params) do
    with {:ok, sig_header} <- get_header(conn, "svix-signature"),
         {:ok, id} <- get_header(conn, "svix-id"),
         {:ok, ts} <- get_header(conn, "svix-timestamp"),
         {:ok, payload} <- read_body_once(conn),
         :ok <- Svix.verify(id, ts, payload, sig_header, resend_webhook_secret()) do
      # Same `svix-id` replay store as `clerk/2`: a signed delivery replayed
      # inside the age window is acknowledged and not handled again.
      if WebhookIdempotency.check(:resend, id) == :proceed do
        payload |> Jason.decode!() |> handle_resend_event()
        _ = WebhookIdempotency.mark_processed(:resend, id)
      end

      json(conn, %{status: "ok"})
    else
      {:error, reason} ->
        conn |> put_status(400) |> json(%{error: to_string(reason)})
    end
  end

  # Resend posts a bounce/complaint per delivery problem. Add the affected
  # recipients to the suppression list so we stop sending to them. Transient
  # bounces (full mailbox, temporary receiving-server issue) are NOT suppressed
  # — only permanent failures and complaints. Other event types (delivered,
  # opened, etc.) are acknowledged and ignored.
  defp handle_resend_event(%{"type" => "email.complained", "data" => data}) do
    suppress_recipients(data, :complained)
  end

  defp handle_resend_event(%{"type" => "email.bounced", "data" => data}) do
    if transient_bounce?(data), do: :ok, else: suppress_recipients(data, :bounced)
  end

  defp handle_resend_event(_), do: :ok

  defp transient_bounce?(%{"bounce" => %{"type" => type}}), do: type == "Transient"
  defp transient_bounce?(_), do: false

  defp suppress_recipients(data, reason) do
    data
    |> Map.get("to", [])
    |> List.wrap()
    |> Enum.each(fn email ->
      case Suppression.suppress(email, reason) do
        {:ok, _} ->
          :ok

        {:error, changeset} ->
          # Log (no raw address — PII; errors are field names + validator
          # messages) so a swallowed insert is diagnosable. We still ack 200 so
          # Resend doesn't retry a payload we can't persist.
          errors = Ecto.Changeset.traverse_errors(changeset, fn {m, _} -> m end)

          Logger.error(
            "Resend suppression insert failed",
            Metadata.with_category(:error, :lifecycle,
              reason_label: reason,
              # noqa: T3.0.6 — Logger metadata only; field names + validator messages, no PII
              reason: inspect(errors)
            )
          )
      end
    end)
  end

  defp resend_webhook_secret, do: Application.get_env(:engram, :resend_webhook_secret)

  defp get_signature(conn) do
    case Plug.Conn.get_req_header(conn, "paddle-signature") do
      [sig] -> {:ok, sig}
      _ -> {:error, "missing paddle-signature header"}
    end
  end

  defp read_body_once(conn) do
    case conn.assigns[:raw_body] do
      nil -> {:error, "no raw body available"}
      body -> {:ok, body}
    end
  end

  # Paddle signs notifications as HMAC-SHA256("<ts>:<body>") with the
  # notification secret. The header is `ts=<unix>;h1=<hex>`, semicolon-
  # delimited. Reject anything older than @max_signature_age_seconds to
  # prevent replay.
  defp verify_signature(payload, sig_header) do
    with {:ok, secret} <- fetch_notification_secret(),
         {:ok, timestamp} <- extract_timestamp(sig_header),
         {:ok, expected_sig} <- extract_h1_signature(sig_header),
         :ok <- Svix.check_age(timestamp, @max_signature_age_seconds) do
      signed_payload = "#{timestamp}:#{payload}"

      computed =
        :crypto.mac(:hmac, :sha256, secret, signed_payload)
        |> Base.encode16(case: :lower)

      if Plug.Crypto.secure_compare(computed, expected_sig) do
        :ok
      else
        {:error, "invalid signature"}
      end
    end
  end

  # Fail clearly when PADDLE_NOTIFICATION_SECRET is missing rather than letting
  # :crypto.mac/4 crash on a nil key. The 400 the caller emits is appropriate:
  # we cannot verify, so we cannot accept.
  defp fetch_notification_secret do
    case Application.get_env(:engram, :paddle_notification_secret) do
      nil -> {:error, "webhook secret not configured"}
      "" -> {:error, "webhook secret not configured"}
      secret when is_binary(secret) -> {:ok, secret}
    end
  end

  defp extract_timestamp(header) do
    case Regex.run(~r/(?:^|;)ts=([^;]*)/, header) do
      [_, ts] -> {:ok, ts}
      _ -> {:error, "invalid signature format"}
    end
  end

  defp extract_h1_signature(header) do
    case Regex.run(~r/h1=([a-f0-9]+)/, header) do
      [_, sig] -> {:ok, sig}
      _ -> {:error, "invalid signature format"}
    end
  end

  # Ecto changesets stringify with their changed values — for webhook events
  # those values come from Paddle (potentially echoing emails or customer
  # input). Reduce to the error tuple list, which carries only field names
  # and validator messages.
  defp format_reason(%Ecto.Changeset{} = cs) do
    # noqa: T3.0.6 — Logger metadata only
    Ecto.Changeset.traverse_errors(cs, fn {msg, _opts} -> msg end) |> inspect()
  end

  defp format_reason(reason) when is_atom(reason), do: reason
  # noqa: T3.0.6 — Logger metadata only
  defp format_reason(reason), do: inspect(reason)

  # ── Clerk webhook helpers ────────────────────────────────────

  defp get_header(conn, name) do
    case Plug.Conn.get_req_header(conn, name) do
      [val | _] -> {:ok, val}
      _ -> {:error, "missing #{name} header"}
    end
  end

  defp clerk_webhook_secret, do: Application.get_env(:engram, :clerk_webhook_secret)
end
