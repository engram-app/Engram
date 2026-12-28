defmodule Engram.Workers.WelcomeEmail do
  @moduledoc """
  The welcome email (`Engram.Mailer.send_welcome/2`), sent once to a user who
  finishes onboarding, behind the `welcome_email` flag (flags-only, default
  OFF).

  `Engram.Onboarding.log_gate_opening/3` calls `first_finish/1` when the
  runtime gate goes from closed to open, whichever step did it. A gate can
  open again (new terms, a deleted vault, a lapsed plan), so the first opening
  claims the user's one `welcome_email` row in `onboarding_actions`, and only
  the call that wrote the row can queue the email.

  The row is written with the flag off too: turning the flag on never mails
  people who finished while it was off.

  An account that finished before this shipped has no row, so its next
  reopening would look like a first. Its questionnaire is older, so nobody is
  mailed more than 7 days after answering it. Turn the flag on no earlier
  than that many days after the release, and no such account can be mailed.
  """

  use Oban.Worker, queue: :events, max_attempts: 10

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Logger.Metadata
  alias Engram.Mailer
  alias Engram.Onboarding
  alias Engram.Onboarding.Action
  alias Engram.Repo
  alias Engram.ServiceConfig

  require Logger

  @action "welcome_email"
  @new_for_days 7

  @doc "Whether the email is sent (`welcome_email`, default off)."
  @spec sending?() :: boolean()
  def sending?, do: ServiceConfig.get(:welcome_email, false) == true

  @doc """
  `user_id`'s gate just opened: claims the welcome and queues the email if it
  is due. Never raises: the onboarding step that called has already happened.
  """
  @spec first_finish(Ecto.UUID.t()) :: :ok
  def first_finish(user_id) do
    due? = sending?() and new?(Accounts.get_user_uncached(user_id))

    Repo.with_tenant!(user_id, fn ->
      if claim!(user_id) and due?, do: Oban.insert!(new(%{user_id: user_id}))
    end)

    Onboarding.evict_actions(user_id)
  rescue
    error ->
      Logger.warning(
        "welcome email not queued",
        Metadata.with_category(:warning, :lifecycle,
          user_id: user_id,
          reason: Metadata.safe_reason(error)
        )
      )

      :ok
  end

  # True for the one call that writes the row: on a conflict Postgres returns
  # no id.
  defp claim!(user_id) do
    %Action{id: id} =
      %Action{}
      |> Action.changeset(%{user_id: user_id, action: @action})
      |> Repo.insert!(on_conflict: :nothing, conflict_target: [:user_id, :action])

    id != nil
  end

  defp new?(%User{onboarding_profile: %{"completed_at" => at}}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> DateTime.diff(DateTime.utc_now(), at, :day) < @new_for_days
      _ -> false
    end
  end

  defp new?(_user), do: false

  # One send: the pacer's wait plus the HTTP retries.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}} = job) do
    with true <- sending?(),
         %User{deleted_at: nil, suspended_at: nil, email: email} = user when is_binary(email) <-
           Accounts.get_user_uncached(user_id) do
      user
      |> Mailer.send_welcome(idempotency_key: "welcome-#{user_id}")
      |> Mailer.job_result(job)
    else
      _ -> :ok
    end
  end
end
