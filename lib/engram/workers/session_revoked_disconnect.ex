defmodule Engram.Workers.SessionRevokedDisconnect do
  @moduledoc """
  Second force-disconnect of a user's sockets after a web session was revoked
  (`Engram.Auth.Clerk.Webhook`).

  Clerk stops issuing tokens to a revoked session at once, but a token it
  already issued stays valid for its 60 s, so a client dropped at the revoke can
  still reconnect with it. When this runs that token is refused. The user's
  other devices reconnect both times.
  """
  # `:events`: a small follow-up a user's action triggers, never behind a long
  # backstop.
  use Oban.Worker, queue: :events, max_attempts: 3

  alias Engram.Auth.SessionInvalidator

  # Clerk's 60 s session token, plus clock drift and queue slack.
  @delay_s 75

  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(user_id),
    do: %{user_id: user_id} |> new(schedule_in: @delay_s) |> Oban.insert()

  # One PubSub broadcast: seconds at most.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(1)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}}),
    do: SessionInvalidator.disconnect_user(user_id)
end
