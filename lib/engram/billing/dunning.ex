defmodule Engram.Billing.Dunning do
  @moduledoc """
  The dunning lifecycle of a subscription, derived from status transitions of
  the one row (see `docs/context/paddle-integration.md`, "Dunning lifecycle").

  Paddle Retain sends the "payment failed" emails and retries; at the end of
  recovery it pauses the subscription. We own the rest: the lapse email, the
  drop to Free, the SPA banner, the resume path and the metrics.

  A transition is read from the row under its `FOR UPDATE` lock
  (`Engram.Billing.update_existing/4`), so a duplicate or retried webhook sees
  the already-applied status and is no transition. That is what makes the
  lapse email once per lapse without a stored flag.
  """

  alias Engram.Billing.Subscription
  alias Engram.Workers.PlanEndedEmail

  @type transition :: :entered | :recovered | :lapsed

  @doc "The dunning transition `previous -> new`, or nil when it is none."
  @spec transition(String.t() | nil, String.t()) :: transition() | nil
  def transition(previous, new) when previous != "past_due" and new == "past_due", do: :entered
  def transition("past_due", new) when new in ~w(active trialing), do: :recovered
  def transition("past_due", new) when new in ~w(paused canceled), do: :lapsed
  def transition(_previous, _new), do: nil

  @doc """
  The status to store when Paddle reports `incoming` for a row now at `current`.

  A paused subscription only reaches `past_due` through a resume (ours or the
  customer portal's) whose charge was declined. Paddle then runs a fresh
  30-day recovery on it. Mirroring that `past_due` would re-grant the paid tier
  (`past_due` is entitled grace) for every declined resume, and the pause that
  follows would send another lapse email. So the row stays `paused` until
  Paddle reports a real outcome (active, paused, canceled).
  `Engram.Billing.Reconciliation` uses this too, so the held row is not drift.
  """
  @spec stored_status(String.t() | nil, String.t() | nil) :: String.t() | nil
  def stored_status("paused", "past_due"), do: "paused"
  def stored_status(_current, incoming), do: incoming

  @doc """
  Runs inside the row's transaction. On a lapse: drops the user to Free for
  good (stamps the Free acceptance, as a cancel does, so a lapsed account is not
  sent back to the plan wizard) and queues the one lapse email, atomically with
  the status write.
  """
  @spec in_transaction(Subscription.t(), Subscription.t()) :: :ok
  def in_transaction(%Subscription{status: previous}, %Subscription{status: new} = updated) do
    if transition(previous, new) == :lapsed, do: lapse(updated), else: :ok
  end

  defp lapse(updated) do
    :ok = Engram.Billing.stamp_free_after_paid(updated)
    {:ok, _job} = PlanEndedEmail.enqueue(updated.user_id)
    :ok
  end

  @doc "After commit: counts the transition (`[:engram, :billing, :dunning]`)."
  @spec report(Subscription.t()) :: :ok
  def report(%Subscription{previous: %{status: previous}, status: new}) do
    if outcome = transition(previous, new) do
      :telemetry.execute([:engram, :billing, :dunning], %{count: 1}, %{outcome: outcome})
    end

    :ok
  end

  def report(%Subscription{}), do: :ok
end
