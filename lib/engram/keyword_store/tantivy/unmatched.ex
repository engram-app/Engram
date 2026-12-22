defmodule Engram.KeywordStore.Tantivy.Unmatched do
  @moduledoc """
  Counts and logs the chunk rows a bulk push (`Tantivy.Bulk`) finds no current
  chunk for (`Engram.Indexing.keyword_docs/3`). Dropped in silence, their
  points stayed in the note's `keep` set with no doc, so every daily diff
  pushed the note again (192 prod notes, 2026-12-19 to 12-21).

  One `[:engram, :keyword_reconcile, :unmatched]` a note (`notes`, `points`),
  by `outcome`:

    * `:covered`: `keyword_docs/3` gave those rows the note's own unmatched
      text, so kwsearch is complete and equal to Postgres after this push.
      Also logged, ids only.
    * `:edited`: the note's content changed since its last index, so its own
      index pass is due and rewrites the rows. They have no doc until then.

  Nothing is re-indexed: a covered note's content is the one its vectors were
  made from, so a repair never has a reason to call Voyage.
  """

  alias Engram.Logger.Metadata
  alias Engram.Notes.Note

  require Logger

  @event [:engram, :keyword_reconcile, :unmatched]

  @doc "Reports one push's `{decrypted note, rows that match no chunk}` pairs."
  @spec report(map(), [{Note.t(), pos_integer()}]) :: :ok
  def report(user, unmatched) do
    Enum.each(unmatched, fn {note, points} ->
      outcome = if Engram.Indexing.content_indexed?(note), do: :covered, else: :edited
      :telemetry.execute(@event, %{notes: 1, points: points}, %{outcome: outcome})

      # An edited note is routine: its own pass is on the way.
      if outcome == :covered do
        Logger.warning(
          "keyword docs: chunk rows match no current chunk, covered",
          Metadata.with_category(:warning, :search,
            user_id: user.id,
            note_id: note.id,
            total_count: points,
            reason: outcome
          )
        )
      end
    end)
  end
end
