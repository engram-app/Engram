defmodule Engram.Workers.DropDownloadCopy do
  @moduledoc """
  Deletes one decrypted download copy from the staging bucket
  (`Engram.Attachments.DownloadCopies.expire/1`): scheduled for when its last
  URL has expired, or queued at once when its file or vault was deleted.

  A later URL moved the expiry: it snoozes to exactly that time. No dedupe:
  a second job for one copy finds nothing to delete. On `events`, never
  behind a copy being made. If every attempt fails, the hourly
  `AttachmentUploadExpiry` retries.
  """
  use Oban.Worker, queue: :events, max_attempts: 10

  alias Engram.Attachments.DownloadCopies

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: Engram.Jobs.capped_backoff(15, attempt - 1, 600, 0.1)

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(1)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: DownloadCopies.expire(args)
end
