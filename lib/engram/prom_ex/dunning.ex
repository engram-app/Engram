defmodule Engram.PromEx.Dunning do
  @moduledoc """
  PromEx plugin for payment recovery (`Engram.Billing.Dunning`).

    * `[:engram, :billing, :dunning]` -> `..._dunning_total`, tag `outcome`:
      `entered` (renewal payment failed), `recovered` (back to active/trialing)
      or `lapsed` (paused or canceled out of past_due; the user is emailed).
    * `..._dunning_past_due_subscriptions`: subscriptions in `past_due` right
      now, polled every 5 minutes. Every app node reports the same DB count:
      aggregate with `max`, never `sum`.

  SaaS only. Alert rules live in engram-infra; none exist for these yet.
  """

  use PromEx.Plugin

  import Ecto.Query, only: [from: 2]

  alias Engram.Billing.Subscription
  alias Engram.PromEx.SafePoll
  alias Engram.Repo

  @gauge_event [:engram, :billing, :past_due]

  @impl true
  def event_metrics(opts) do
    prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :dunning)

    Event.build(:engram_dunning_event_metrics, [
      counter(
        prefix ++ [:total],
        event_name: [:engram, :billing, :dunning],
        description:
          "Payment recovery transitions by outcome: entered | recovered | lapsed (paused or canceled out of past_due).",
        tags: [:outcome]
      )
    ])
  end

  @impl true
  def polling_metrics(opts) do
    prefix = PromEx.metric_prefix(Keyword.fetch!(opts, :otp_app), :dunning)
    poll_rate = Keyword.get(opts, :dunning_poll_rate, :timer.minutes(5))

    Polling.build(
      :engram_dunning_polling_metrics,
      poll_rate,
      {__MODULE__, :execute_dunning_metrics, []},
      [
        last_value(
          prefix ++ [:past_due, :subscriptions],
          event_name: @gauge_event,
          measurement: :count,
          description:
            "Subscriptions in past_due now. Aggregate with max, never sum: every node reports the same DB count."
        )
      ]
    )
  end

  @spec execute_dunning_metrics() :: :ok
  def execute_dunning_metrics do
    with true <- Application.get_env(:engram, :billing_enabled, false),
         {:ok, count} <- SafePoll.run("dunning", &past_due_count/0) do
      :telemetry.execute(@gauge_event, %{count: count}, %{})
    end

    :ok
  end

  # Spans every tenant, so it reads through the maintenance pool
  # (`maintenance_all`), the sanctioned path for cross-tenant sweeps, as
  # `Billing.Reconciliation` does. The app pool with no tenant would also see
  # every row today, but only through `subscriptions_discovery`, a policy that
  # exists for the Paddle webhook lookup and must not grow a metrics caller.
  defp past_due_count do
    Repo.cross_tenant(fn ->
      Repo.maintenance().one(
        from(s in Subscription, where: s.status == "past_due", select: count(s.id))
      )
    end)
  end
end
