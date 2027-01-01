defmodule Engram.Workers.DeleteNoteIndex do
  @moduledoc """
  Oban worker: deletes Qdrant points and DB chunks for a soft-deleted note.

  While `trashed_vectors_keep_hours` is set (`Engram.Indexing.TrashedVectors`)
  a note still inside that wait loses only its links, name terms and keyword
  docs here; `Engram.Workers.PurgeTrashedVectors` removes the rest later. A
  note past the wait (an `OrphanSweep` re-enqueue) loses everything here.

  Enqueued from `Notes.delete_note/3`. Args carry `path_hmac` (base64), not
  plaintext `path` — see encryption tier-3 audit T3.2 / H3. Plaintext in
  `oban_jobs.args` JSONB defeats Phase B at-rest encryption for the
  duration of any in-flight or recently-completed job.
  """

  # Priority 1: yields the shared `indexing` lane to ExtractNoteLinks (0),
  # whose edges make a just-written link resolve (ObanQueueConfigTest).
  use Oban.Worker, queue: :indexing, priority: 1, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  alias Engram.Indexing
  alias Engram.Indexing.TrashedVectors
  alias Engram.Links
  alias Engram.Logger.Metadata
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Vector.Qdrant
  alias Engram.Workers.PurgeTrashedVectors
  alias Engram.Workers.TrashPurgeOwner

  require Logger

  @max_snoozes 20
  # A node reads its flags within seconds of booting.
  @unsettled_snooze_s 5

  @doc """
  The job for a trashed `note` (anything with `:id`, `:user_id`, `:vault_id`
  and raw `:path_hmac` bytes). T3.2: `path_hmac` goes in base64, never the
  plaintext path. `dedupe: true` (OrphanSweep's re-enqueue) skips the insert
  while an open job for the note exists (`Engram.Jobs` policy).
  """
  @spec job(map(), keyword()) :: Oban.Job.changeset()
  def job(note, opts \\ []) do
    opts = if Keyword.get(opts, :dedupe), do: [unique: Engram.Jobs.unique(__MODULE__)], else: []

    new(
      %{
        note_id: note.id,
        user_id: note.user_id,
        vault_id: note.vault_id,
        path_hmac: Base.encode64(note.path_hmac)
      },
      opts
    )
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  # T3.7 — NO rotation gate needed here. `Indexing.delete_note_index/1` only
  # uses `path_hmac` as a filter key to delete Qdrant points and DB chunk rows;
  # `Links.on_note_soft_deleted/2` is raw SQL (no decrypt). Neither touches
  # the DEK.
  #
  # Jobs enqueued before resolve-on-read may still carry a `basename_hmac`
  # arg; it is ignored.
  @impl Oban.Worker
  def perform(%Oban.Job{
        meta: meta,
        args: %{
          "note_id" => note_id,
          "user_id" => user_id,
          "vault_id" => vault_id,
          "path_hmac" => path_hmac_b64
        }
      }) do
    # `Indexing.delete_note_index/1` reads `note.path_hmac` directly. We
    # decode the base64 arg back into the raw HMAC bytes the function
    # expects on `note` rows. Skipping the user/vault enrichment because
    # `Indexing.delete_note_index/1` only needs a struct-like with
    # `:user_id`, `:vault_id`, `:path_hmac`, and `:id`.
    case Base.decode64(path_hmac_b64) do
      {:ok, path_hmac} ->
        note = %{id: note_id, user_id: user_id, vault_id: vault_id, path_hmac: path_hmac}

        # #1610: the note was resurrected before this ran (id-keyed rename,
        # restore). Wiping its index now would leave a live note unsearchable.
        #
        # This check is unlocked; `trashed_only: true` re-checks under the
        # note's row lock before the chunk rows go (`Indexing.delete_note_index/2`).
        case trashed_at(user_id, note_id) do
          :live -> :ok
          deleted_at -> remove(note, deleted_at, meta)
        end

      :error ->
        {:discard, "invalid path_hmac base64 for note_id=#{note_id}"}
    end
  end

  # T3.2 — defensive fall-through. The strict head above expects the
  # post-T3.2 arg shape; the migration that ships in this PR deletes any
  # in-flight jobs carrying the legacy `path` key, but deploy ordering is
  # not load-bearing on this clause: any unrecognized shape is discarded
  # with a structured reason so a stale enqueue from a rolled-back deploy
  # does not raise FunctionClauseError + retry storm. Crucially, the
  # legacy `path` plaintext key is exactly the leak T3.2/H3 closed —
  # there is no scenario where we want to "process" such a job.
  def perform(%Oban.Job{args: args}) do
    {:discard, "T3.2 legacy or malformed args (keys=#{inspect(Map.keys(args))})"}
  end

  # `deleted_at` is nil for a note whose row is gone.
  defp remove(note, deleted_at, meta) do
    cond do
      not TrashedVectors.settled?() -> {:snooze, @unsettled_snooze_s}
      deleted_at != nil and TrashedVectors.keep?(deleted_at) -> unlink_then_keep_vectors(note)
      true -> unlink_then_delete_index(note, meta)
    end
  end

  # Postgres only. The purge is armed before the keyword docs go, so no failure
  # leaves the vectors with nobody to remove them.
  defp unlink_then_keep_vectors(note) do
    :ok = unlink(note)
    :ok = PurgeTrashedVectors.arm(note.user_id)
    Indexing.unlist_trashed_note(note)
  end

  # A failed Qdrant delete is returned (or, for an outage, snoozed) so Oban
  # retries it (#1608). Discarding
  # it left both the rows and the points, and the deleted note kept answering
  # searches with nothing left to retry the delete.
  #
  # The local work runs FIRST, and the retryable remote delete last. Behind the
  # delete, a brief Qdrant 5xx would burn all three attempts and the note would
  # keep its outgoing edges forever, since nothing re-enqueues this job. Each
  # step here is idempotent, so a retry repeating them is free.
  defp unlink_then_delete_index(%{id: note_id} = note, meta) do
    :ok = unlink(note)

    # Strict mode never refuses a delete; mapped anyway so a refusal is a
    # snooze here like on every other Qdrant writer. An outage snoozes too:
    # three attempts with Oban's backoff burn in under a minute, and a
    # discarded job waits for OrphanSweep's daily re-enqueue.
    case Indexing.delete_note_index(note, trashed_only: true) do
      {:error, :qdrant_backpressure} ->
        Qdrant.backpressure_snooze(:refused)

      {:error, :qdrant_wait_timeout} ->
        Qdrant.wait_timeout_snooze()

      {:error, reason} = error ->
        outage(reason, error, meta, note_id)

      other ->
        other
    end
  end

  defp unlink(%{id: note_id, user_id: user_id}) do
    # #591: the note is gone, drop its outgoing edges.
    :ok = Links.on_note_soft_deleted(user_id, note_id)
    # S1: its name terms go too (Postgres only).
    :ok = Engram.Search.NameTerms.on_note_deleted(user_id, note_id)
    # The owner's trash purge, for when this note expires.
    TrashPurgeOwner.arm(user_id)
  end

  @doc "Snoozes a job may spend waiting out a Qdrant outage (~20 to 30 min)."
  def max_snoozes, do: @max_snoozes

  # Snoozes cost no attempt, so an outage that never clears (a broken shard,
  # a server bug on one filter) would snooze forever, alert nothing, and the
  # open job would block OrphanSweep's unique re-enqueue. Past the cap the
  # error goes to Oban (recorded, retried, then discarded) with an error log
  # that ships to Loki; the sweep's daily step re-queues the note.
  defp outage(reason, error, meta, note_id) do
    cond do
      not Qdrant.transient_error?(reason) ->
        error

      Map.get(meta || %{}, "snoozed", 0) < @max_snoozes ->
        Qdrant.transient_snooze()

      true ->
        Logger.error(
          "delete_note_index snooze cap reached, failing to Oban",
          Metadata.with_category(:error, :oban,
            note_id: note_id,
            reason: Metadata.safe_reason(reason)
          )
        )

        error
    end
  end

  # `:live`, when the note was trashed, or nil (no such note).
  defp trashed_at(user_id, note_id) do
    note = from(n in Note, where: n.id == ^note_id and n.kind == "note", select: {n.deleted_at})

    case Repo.with_tenant!(user_id, fn -> Repo.one(note) end) do
      {nil} -> :live
      {deleted_at} -> deleted_at
      nil -> nil
    end
  end
end
