defmodule Engram.Workers.TrashPurgeNote do
  @moduledoc """
  Strips ONE trashed note whose strip raised inside a `TrashPurgeOwner` batch
  (SQL phase 2 T1c, spec D1). The batch hands the note here and goes on with
  the others, so one bad note can no longer crash the batch job and, being
  the oldest, lead every later run.

  No ledger table: Oban's attempts, backoff, recorded error and discard after
  `max_attempts` are the bookkeeping. A discard alerts through the existing
  Oban discard alerting and counts `trash_purge_failed_total{reason="discarded"}`;
  the root cause of a discarded note is fixed by hand.

  One job per note (`Engram.Jobs` policy, keyed on `note_id`, live or
  discarded), and `TrashPurgeOwner` skips a note that has one
  (`Engram.Jobs.reject_held/2`), so the batch never takes a note this job owns.

  Same safety as the batch: `HardDelete.strip_trashed/2` re-checks
  `deleted_at` and the owner's window under the row lock, so a note restored
  since the hand-off is kept. Does nothing while the `trash_purge` flag is
  off (the flag's rollback stops these too); the note is found again once it
  is back on.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Notes.HardDelete
  alias Engram.ServiceConfig
  alias Engram.Workers.TrashPurgeOwner

  @doc "The job for `note` (`:id`, `:user_id`, `:vault_id`): ids only, no content."
  @spec job(%{id: Ecto.UUID.t(), user_id: Ecto.UUID.t(), vault_id: Ecto.UUID.t()}) ::
          Oban.Job.changeset()
  def job(note), do: new(%{note_id: note.id, user_id: note.user_id, vault_id: note.vault_id})

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"note_id" => id, "user_id" => user_id, "vault_id" => vault_id}} = job
      ) do
    if ServiceConfig.get(:trash_purge, false) == true do
      note = %{id: id, user_id: user_id, vault_id: vault_id}
      strip(note, TrashPurgeOwner.cutoff(user_id, DateTime.utc_now()), job)
    else
      :ok
    end
  end

  # `:stripped` and `:kept` both end the job. An error or a raise goes back
  # to Oban for a retry; the last attempt's is counted as the discard.
  defp strip(note, cutoff, job) do
    case HardDelete.strip_trashed(note, cutoff) do
      {:error, _reason} = error ->
        count_discard(job)
        error

      _stripped_or_kept ->
        :ok
    end
  rescue
    e ->
      count_discard(job)
      reraise e, __STACKTRACE__
  end

  defp count_discard(%Oban.Job{attempt: attempt, max_attempts: max}) when attempt >= max,
    do: TrashPurgeOwner.count_failed("discarded")

  defp count_discard(_job), do: :ok
end
