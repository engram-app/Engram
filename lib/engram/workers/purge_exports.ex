defmodule Engram.Workers.PurgeExports do
  @moduledoc """
  Deletes what an account delete could not delete of the account's exports.

  An export is a readable copy of everything the user had, and its row, the
  only record of where it is, goes with the account. So
  `Engram.Accounts.Lifecycle.hard_delete/2` inserts this job in the same
  transaction, with the `Engram.Accounts.Export.Store` entries still to
  delete: bucket, key and upload id, built from ids only.

  Every entry is tried on every run: deleting what is gone is `:ok`.
  """
  # Privacy, like `PurgeUserVectors`: 20 attempts on Oban's backoff span days,
  # so an outage delays the delete rather than dropping it.
  use Oban.Worker, queue: :events, max_attempts: 20

  alias Engram.Accounts.Export.Store
  alias Engram.Logger.Metadata

  @spec enqueue([map()]) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(entries), do: %{"entries" => entries} |> new() |> Oban.insert()

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"entries" => entries}}) do
    case Store.purge(entries) do
      [] -> :ok
      [{_entry, reason} | _] -> {:error, Metadata.safe_reason(reason)}
    end
  end
end
