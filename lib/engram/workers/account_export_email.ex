defmodule Engram.Workers.AccountExportEmail do
  @moduledoc """
  Tells the user their account export is ready (`Engram.Mailer.send_export_ready/3`).
  Queued in the transaction that makes it ready, so a provider rate limit
  snoozes the email instead of the export. Sends nothing once the export
  expired or its account is gone.
  """

  use Oban.Worker, queue: :events, max_attempts: 10

  alias Engram.Accounts
  alias Engram.Accounts.Export
  alias Engram.Accounts.Export.Schema
  alias Engram.Accounts.User
  alias Engram.Mailer

  @doc "Queues the email. Call it inside the transaction that marks the export ready."
  @spec enqueue!(Schema.t()) :: Oban.Job.t()
  def enqueue!(%Schema{} = export),
    do: Oban.insert!(new(%{export_id: export.id, user_id: export.user_id}))

  # One send: the pacer's wait plus the HTTP retries.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"export_id" => id, "user_id" => user_id}} = job) do
    with %User{deleted_at: nil} = user <- Accounts.get_user_uncached(user_id),
         {:ok, export} <- Export.get(user, id),
         true <- Export.downloadable?(export) do
      user
      |> Mailer.send_export_ready(DateTime.to_date(export.expires_at),
        idempotency_key: "account-export-#{id}"
      )
      |> Mailer.job_result(job)
    else
      _ -> :ok
    end
  end
end
