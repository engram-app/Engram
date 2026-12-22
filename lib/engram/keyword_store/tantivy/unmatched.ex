defmodule Engram.KeywordStore.Tantivy.Unmatched do
  @moduledoc """
  What a bulk push (`Tantivy.Bulk`) does about chunk rows it could make no
  doc for: rows whose text the note's current content no longer yields
  (`Engram.Indexing.keyword_docs/3`). Their points stay in the note's `keep`
  set, so kwsearch keeps differing from Postgres and every daily diff pushes
  the note again. Dropped in silence, that never healed (192 prod notes,
  2026-12-19 to 12-21).

  Every such note is counted (`[:engram, :keyword_reconcile, :unmatched]`,
  `notes` and `points`) by `outcome`:

    * `:edited`: its content changed since its last index, so its own index
      pass is due and rewrites the rows. Nothing to do here.
    * `:reindex`: queued for one re-index (`RebuildStaleNote.enqueue_reread/2`),
      which rewrites every row from the current content. The next walk pushes
      the note whole.
    * `:tried`: queued today already, or on #{3} days for this content, and
      still unmatched. Not queued again.
    * `:capped`: #{1_000} notes are already being tracked. Not queued.

  ## Cost bound

  The re-index reuses the vector of every chunk whose fingerprint still
  matches (0 Voyage tokens), so it pays for the unmatched chunks at most.

  It runs again on the next #{2} days the note is still unmatched, because a
  job can be discarded (a Voyage outage past its #{5} attempts). That pays only
  for what a failed try did not store: after a try that ran, every row has a
  fingerprint of the current content, so a repeat reuses every vector. Then
  the note is left alone for #{30} days.

  The tries are a persisted map (`Engram.Maintenance.Cursor`) of note id to
  content hash, last day and count. An entry goes when a push finds the note
  whole, else #{30} days after its last try: a re-index writes the note's docs
  through the feed, so a healed note equals Postgres and no later walk pushes
  it, and a deleted note is never pushed at all. The jobs are paced by the
  maintenance token bucket.
  """

  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.Note
  alias Engram.Workers.RebuildStaleNote

  require Logger

  @cursor "keyword_unmatched"
  # ponytail: one JSON row, ~130 bytes a note. A table if this ever fills.
  @max_notes 1_000
  @max_tries 3
  @forget_days 30
  @event [:engram, :keyword_reconcile, :unmatched]

  @doc """
  Handles one push of `user_id`'s notes: `unmatched` maps a note id to
  `{note, rows without a doc}`, `matched` lists the notes whose every row has
  one (or that are gone). Called outside any transaction, under the
  reconcile's run lock.
  """
  @spec handle(String.t(), %{String.t() => {Note.t(), pos_integer()}}, [String.t()]) :: :ok
  def handle(user_id, unmatched, matched) do
    before = Cursor.get(@cursor) || %{}
    today = Date.to_iso8601(Date.utc_today())
    expired = Date.utc_today() |> Date.add(-@forget_days) |> Date.to_iso8601()

    kept =
      before
      |> Map.drop(matched)
      |> Map.reject(fn {_id, %{"on" => on}} -> on <= expired end)

    tried =
      Enum.reduce(unmatched, kept, fn {id, {note, points}}, tried ->
        tries = tries(tried[id], note)
        outcome = outcome(note, tried, tries, today)
        report(user_id, id, points, outcome)

        if outcome == :reindex do
          :ok = RebuildStaleNote.enqueue_reread(id, user_id)
          Map.put(tried, id, %{"tag" => tag(note), "on" => today, "tries" => tries + 1})
        else
          tried
        end
      end)

    if tried == before, do: :ok, else: Cursor.put(@cursor, tried)
  end

  # How often this content was queued before.
  defp tries(%{"tag" => tag, "tries" => n}, note), do: if(tag == tag(note), do: n, else: 0)
  defp tries(nil, _note), do: 0

  defp outcome(note, tried, tries, today) do
    cond do
      note.content_hash != note.embed_hash -> :edited
      tries >= @max_tries or (tries > 0 and tried[note.id]["on"] == today) -> :tried
      map_size(tried) >= @max_notes and not is_map_key(tried, note.id) -> :capped
      true -> :reindex
    end
  end

  # The content hash is keyed per user (`Crypto.dek_content_hash_key/1`).
  defp tag(note), do: String.slice(note.content_hash || "", 0, 16)

  defp report(user_id, note_id, points, outcome) do
    :telemetry.execute(@event, %{notes: 1, points: points}, %{outcome: outcome})

    # An edited note is routine: its own pass is on the way.
    if outcome != :edited do
      Logger.warning(
        "keyword docs missing for stored chunks",
        Metadata.with_category(:warning, :search,
          user_id: user_id,
          note_id: note_id,
          total_count: points,
          reason: outcome
        )
      )
    end

    :ok
  end
end
