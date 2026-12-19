defmodule Engram.Email.SendRate do
  @moduledoc """
  Sender-level pace for every outbound email, held in `Engram.Mailer`'s one
  send funnel so no path (the inactivity sweep, legal notices, welcome mail)
  can burst past the provider's limit.

  Resend allows 10 requests a second per account. The bucket is the shared
  `EngramWeb.RateLimiter` (cluster-wide on `:distributed_ets` in prod), a
  fixed window: `limit` sends at the end of one window plus `limit` at the
  start of the next can land inside one second, so the default of 4 a second
  keeps the worst case at 8, under 10.

  A caller over the limit sleeps until the window rolls. One that has waited
  `max_wait_ms` in total gets `{:error, {:rate_limited, nil}}`, the shape a
  provider 429 has, so an Oban email worker snoozes it (`Mailer.job_result/2`)
  instead of blocking its queue.

  2026-12-19: the inactivity sweep sent in a tight loop and 23 users got a
  Resend 429 in one run (Engram #3117).
  """

  @key "email:send"
  @defaults [limit: 4, scale_ms: 1_000, max_wait_ms: 15_000]

  @doc "The production pace, for tests that run against it."
  def defaults, do: @defaults

  @spec await() :: :ok | {:error, {:rate_limited, nil}}
  def await do
    opts = Keyword.merge(@defaults, Application.get_env(:engram, :email_send_rate, []))
    await(opts[:limit], opts[:scale_ms], opts[:max_wait_ms])
  end

  defp await(limit, scale_ms, budget_ms) do
    case EngramWeb.RateLimiter.hit(@key, scale_ms, limit, :email) do
      {:allow, _count} ->
        :ok

      {:deny, _retry_ms} when budget_ms <= 0 ->
        {:error, {:rate_limited, nil}}

      {:deny, _retry_ms} ->
        # Sleep to the window edge read from the limiter's own clock, plus a
        # little jitter so waiting senders do not all hit the new window at once.
        wait = EngramWeb.RateLimiter.window_reset_ms(scale_ms) + :rand.uniform(20)
        Process.sleep(wait)
        await(limit, scale_ms, budget_ms - wait)
    end
  end
end
