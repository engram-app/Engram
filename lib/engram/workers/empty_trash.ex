defmodule Engram.Workers.EmptyTrash do
  @moduledoc """
  "Empty trash" of one vault, in the background (`Engram.Trash.Erase.empty/4`):
  a trash can hold tens of thousands of items, too many for one request.

  Erases only what was deleted before `before`, the moment the user confirmed.
  Batches for at most `@budget_ms`, then snoozes to the back of the `cleanup`
  queue, so a big one cannot hold it from others. Safe to run twice: a second
  run finds nothing.

  Items the search index or the storage would not let go stay in the trash and
  the job fails, to be retried; the Trash page says it is still working until
  then. If every attempt fails, the discard alerts and the items are still
  listed.
  """
  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 10,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Trash.Erase

  @budget_ms :timer.seconds(30)

  @spec job(map(), map(), DateTime.t()) :: Oban.Job.changeset()
  def job(user, vault, %DateTime{} = before) do
    new(%{user_id: user.id, vault_id: vault.id, before: DateTime.to_iso8601(before)})
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    %{"user_id" => user_id, "vault_id" => vault_id, "before" => before} = args
    {:ok, before, 0} = DateTime.from_iso8601(before)
    deadline = System.monotonic_time(:millisecond) + @budget_ms

    case Erase.empty(%{id: user_id}, %{id: vault_id}, before, deadline) do
      :done -> :ok
      :more -> {:snooze, 1}
      :left -> {:error, "items left in the trash"}
    end
  end
end
