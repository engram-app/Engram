defmodule Engram.Workers.CopyAttachment do
  @moduledoc """
  Decrypts one attachment into the private staging bucket for an MCP
  download (`Engram.Attachments.DownloadCopies.run/1`; spec
  `docs/superpowers/specs/2026-12-24-mcp-direct-downloads.md`). A thin
  shell: the logic is `DownloadCopies`'.

  Args are `copy_id`, `user_id` and `size_bytes` (for the timeout) only: the
  object's key is a secret and stays on the row.

    * Queue `attachment_copy`, 2 per worker node: a person is waiting, so it
      never stands behind a v3 seal or verify.
    * Unique on `copy_id` (`Engram.Jobs`), `executing` included.
    * Retries are quick (2, 4, 8 s): the agent is polling. The last failed
      attempt ends the copy, and the server route serves the file.
  """
  use Oban.Worker,
    queue: :attachment_copy,
    max_attempts: 4,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Attachments.DownloadCopies
  alias Engram.Workers.VerifyAttachment

  # A copy reads and writes one segment at a time, where a verify only
  # reads, several at once.
  @copy_factor 4

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: Engram.Jobs.capped_backoff(2, attempt - 1, 30, 0.1)

  @impl Oban.Worker
  def timeout(%Oban.Job{args: args}), do: timeout_ms(args["size_bytes"])

  @doc "4 x `VerifyAttachment.timeout_ms/1`, at most the longest a worker may have."
  @spec timeout_ms(non_neg_integer() | nil) :: pos_integer()
  def timeout_ms(size),
    do: min(@copy_factor * VerifyAttachment.timeout_ms(size), Engram.Jobs.longest_timeout())

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, attempt: attempt, max_attempts: max}) do
    case DownloadCopies.run(args) do
      {:error, _} = err when attempt >= max ->
        :ok = DownloadCopies.give_up(args)
        err

      other ->
        other
    end
  end
end
