defmodule Engram.Workers.AccountDeletedEmail do
  @moduledoc """
  Sends the account-deleted notice from an Oban job, so a full pacer or a
  provider 429 snoozes it (`Engram.Mailer.job_result/2`) instead of dropping
  it inside the delete request.

  A user or Clerk delete removes the user row right away, so the job cannot
  look the address up. It carries the address and locale encrypted with the
  endpoint key, never in the clear.
  """

  use Oban.Worker, queue: :events, max_attempts: 10

  alias Engram.Accounts.User
  alias Engram.KeyRing
  alias Engram.Logger.Metadata
  alias Engram.Mailer

  require Logger

  @salt "account deleted email"
  # Outlasts the longest snooze, a monthly quota.
  @max_age 35 * 86_400

  @doc "Queues the notice. Call it inside the transaction that marks the account."
  @spec enqueue!(User.t(), Engram.Accounts.Lifecycle.reason()) :: Oban.Job.t()
  def enqueue!(%User{} = user, reason) do
    recipient =
      Phoenix.Token.encrypt(KeyRing.secret_key_base(), @salt, {user.email, user.locale},
        max_age: @max_age
      )

    %{
      recipient: recipient,
      reason: reason,
      idempotency_key: "account-deleted-#{user.id}-#{Date.utc_today()}"
    }
    |> new()
    |> Oban.insert!()
  end

  # One send: the pacer's wait plus the HTTP retries.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"recipient" => sealed, "reason" => reason} = args} = job) do
    case KeyRing.verify(
           KeyRing.secret_key_bases(),
           &Phoenix.Token.decrypt(&1, @salt, sealed, max_age: @max_age)
         ) do
      {:ok, {email, locale}, _key} ->
        %User{email: email, locale: locale}
        |> Mailer.send_account_deleted_notice(String.to_existing_atom(reason),
          idempotency_key: args["idempotency_key"]
        )
        |> Mailer.job_result(job)

      :error ->
        Logger.error(
          "Account-deleted notice dropped: recipient unreadable",
          Metadata.with_category(:error, :lifecycle, reason_label: :unreadable_recipient)
        )

        {:cancel, :unreadable_recipient}
    end
  end
end
