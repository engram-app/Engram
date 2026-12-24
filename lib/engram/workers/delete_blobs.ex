defmodule Engram.Workers.DeleteBlobs do
  @moduledoc """
  Retries a bulk blob delete that failed after its rows were deleted
  (`Engram.Notes.HardDelete.delete_blobs/1`). The rows were the only record of
  the keys, so without this job a storage failure would keep erased text in the
  bucket for good. The log cannot stand in for it: `RedactFilter` scrubs keys.

  Args hold storage keys: UUIDs only, no path or content (`Engram.Storage`).
  Deleting a key twice is harmless, so a retry sends them all again. Oban's
  attempts span days of storage outage, and a discard alerts.
  """

  use Oban.Worker, queue: :cleanup, max_attempts: 20

  alias Engram.Logger.Metadata
  alias Engram.Storage

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"keys" => keys}}) do
    case Storage.delete_keys(keys) do
      {_gone, []} ->
        :ok

      {_gone, [{_key, reason} | _] = failed} ->
        {:error, "#{length(failed)} blobs left: #{Metadata.safe_reason(reason)}"}
    end
  end
end
