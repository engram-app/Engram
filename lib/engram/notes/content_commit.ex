defmodule Engram.Notes.ContentCommit do
  @moduledoc """
  The jobs every note CONTENT change needs, in one place.

  Called by `Engram.Workers.NoteCommitted`, the outbox job every single-note
  content write (the CRDT checkpoint, a genesis body, both content branches
  of `Notes.upsert_note/4`) inserts in its own transaction when the content
  hash actually changed (R6).

  `:finalize?` is required: `Engram.Notes.Revisions.finalize?/3` for the
  write, so a create or a write history did not record enqueues no
  `FinalizeRevision`.

  `:embed_settle` is passed to `EmbedNote.new_debounced/3` as `settle:`
  (`:agent` for an MCP write; absent means the default settle). A write
  with neither that, a backfill `:embed_priority` nor `:first_index?` (a
  never-embedded note, which a live create ranks at 0) is a typed edit: its
  pass is keyword-only and its dense pass waits for the note to settle
  (`defer_dense:`, `Engram.Workers.EmbedNoteDense`).

  `:links_now?` (an MCP or external REST write) schedules the link extraction
  with no typing delay (`ExtractNoteLinks.new_debounced/3`).

  Returns the first failed insert, if any (Enqueue logs it); the dispatcher
  job fails on it so Oban retries.

  Site-specific work stays at the site: the checkpoint's announce, upsert's
  broadcast and link rebind.
  """
  alias Engram.Jobs
  alias Engram.Notes.Enqueue
  alias Engram.Workers.{EmbedNote, ExtractNoteLinks, FinalizeRevision}

  @spec enqueue_jobs(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def enqueue_jobs(note_id, user_id, opts \\ []) when is_binary(note_id) and is_binary(user_id) do
    priority = Keyword.get(opts, :embed_priority, 0)
    settle = Keyword.get(opts, :embed_settle)
    first_index? = Keyword.get(opts, :first_index?, false)

    # Backfill rank here is a never-embedded note: a first sync or bulk create.
    reason = if priority == EmbedNote.backfill_priority(), do: :first_sync

    [
      # A typed edit of an embedded note (interactive rank, no agent settle)
      # defers its dense pass until the note settles (`EmbedNoteDense`); a
      # first index (backfill rank, or a live create's 0) and an agent write
      # embed at once.
      EmbedNote.insert_debounced(note_id, user_id,
        priority: priority,
        settle: settle,
        actor: Keyword.get(opts, :embed_actor, :system),
        reason: reason,
        defer_dense: priority == 0 and is_nil(settle) and not first_index?
      ),
      # #648 lever 1: cheap edge extraction must not ride the embed debounce
      # (30s) or the embed budget gate; ~2s leading edge, none for an agent.
      # A bulk create's link extraction must not sit ahead of a live edit's
      # in `indexing` (`EmbedNote.links_priority/1`); every other write's
      # links run at 0 even while its embed still ranks as backfill.
      Enqueue.enqueue(
        ExtractNoteLinks.new_debounced(
          note_id,
          user_id,
          Keyword.get(opts, :links_now?, false),
          Keyword.get(opts, :links_priority, 0)
        ),
        "extract_note_links",
        &Jobs.insert_promoting/1
      ),
      # #1710: move any version copy this write's transaction left behind.
      if(Keyword.fetch!(opts, :finalize?),
        do: Enqueue.enqueue(FinalizeRevision.job(note_id, user_id), "finalize_revision"),
        else: {:ok, :skipped}
      )
    ]
    # Every insert is attempted; the first failure is returned (already
    # logged by Enqueue). Each job is unique, so a caller that retries the
    # whole set (Workers.NoteCommitted) does not duplicate the ones that landed.
    |> Enum.find(:ok, &match?({:error, _}, &1))
  end

  @doc """
  `enqueue_jobs/3` for many notes of one user at once, without the finalize
  job (its only caller, a trash restore, never records a version): one
  chunked bulk insert per worker instead of two unique inserts per note.

  `entries` is `[{note_id, embed_priority}]`; a backfill-ranked job is filed
  under the `restore` metric reason. `insert_all` ignores `unique`,
  so each worker's pending ids are dropped first, the way its own `unique`
  would: `EmbedNote.reject_already_queued/2` (which also promotes a pending
  job ranked worse than the new priority, so a restore never inherits a
  backfill slot) and `Jobs.reject_pending/3` for the link extraction, which
  promotes the same way. Link jobs rank live (`EmbedNote.links_priority/1`).
  Raises on a database error: called inside the caller's transaction, the
  jobs commit or roll back with it.
  """
  @spec enqueue_jobs_bulk([{String.t(), non_neg_integer()}], String.t()) :: :ok
  def enqueue_jobs_bulk([], _user_id), do: :ok

  def enqueue_jobs_bulk(entries, user_id) when is_binary(user_id) do
    embeds =
      entries
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Enum.flat_map(fn {priority, ids} ->
        ids
        |> EmbedNote.reject_already_queued(priority)
        |> Enum.map(&EmbedNote.new_debounced(&1, user_id, priority: priority, reason: :restore))
      end)

    # A restore is a person's action, not a bulk create: its links rank live
    # (`EmbedNote.links_priority/1`), though its never-embedded notes' embeds
    # rank as backfill.
    links_priority = EmbedNote.links_priority(nil)

    links =
      ExtractNoteLinks
      |> Jobs.reject_pending(Enum.map(entries, &elem(&1, 0)),
        executing: false,
        promote_to: links_priority
      )
      |> Enum.map(&ExtractNoteLinks.new_debounced(&1, user_id, false, links_priority))

    jobs = embeds ++ links

    _ = Jobs.insert_chunked(jobs)
    :ok
  end
end
