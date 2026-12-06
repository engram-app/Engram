defmodule Engram.Workers.PlanEndedEmail do
  @moduledoc """
  Oban worker: tells a user their paid plan ended after payment recovery ran
  out (`Engram.Billing.Dunning`). Enqueued once per lapse, in the same
  transaction as the status change, so a crash cannot lose it and a duplicate
  webhook cannot repeat it. Sends nothing if the plan came back before the job
  ran.
  """

  use Oban.Worker, queue: :events, max_attempts: 5

  alias Engram.Accounts
  alias Engram.Billing
  alias Engram.Billing.Subscription
  alias Engram.Mailer

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(30)

  @spec enqueue(String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(user_id), do: %{user_id: user_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}}) do
    with %{deleted_at: nil} = user <- Accounts.get_user(user_id),
         %Subscription{status: status, tier: tier}
         when status in ~w(paused canceled) and tier in ~w(starter pro) <-
           Billing.get_subscription(user) do
      case Mailer.send_plan_ended(user, tier) do
        {:error, :suppressed} -> :ok
        {:error, reason} -> {:error, reason}
        _sent -> :ok
      end
    else
      _gone_or_recovered -> :ok
    end
  end
end
