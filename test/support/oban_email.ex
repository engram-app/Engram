defmodule Engram.Test.ObanEmail do
  @moduledoc "Runs the queued account-deleted notices, as the `events` queue would."

  use Oban.Testing, repo: Engram.Repo

  alias Engram.Workers.AccountDeletedEmail

  def deliver_account_notices do
    for job <- all_enqueued(worker: AccountDeletedEmail),
        do: :ok = perform_job(AccountDeletedEmail, job.args)
  end
end
