defmodule Engram.Notes.ChunkPoint do
  @moduledoc """
  One row per Qdrant point: what search shows for a hit (Task 11, lean
  table, notes-chunks-hyperopt 2.4/2.4b): the only table of chunk rows
  since step 3 of retiring `chunks`; read by search (`Notes.search_hits_by_qdrant_points/2`).

  `slice_sum` is the keyed checksum of the chunk's display text (`Indexing.text_sum/2`);
  search re-derives a small note's chunk from its content and checks it.
  0 marks a row whose keyword doc holds covering text
  (`Engram.Indexing.ChunkRows.mark_covered!/3`).
  The table still holds a `display_ct` column (a sealed second copy of old
  big-note chunks, no longer written or read); this schema does not name it,
  so the contract release can drop it without breaking a struct select from
  a release at or above the floor (SQL phase 2, C1).
  `member_fps`: a merged point's member
  fingerprints, 8-byte prefixes concatenated.

  `context_hmac`: the chunk-reuse fingerprint (`Engram.Indexing.ChunkRows`
  clears and re-keys it). A row copied from the legacy `chunks` table (R4's
  copy, or `Engram.Release.ChunksContract` on an install whose copy was
  still open) carries none.

  `no_point`: true when Qdrant holds no point for the row on purpose
  (`Engram.Indexing.EmptyPoints`). NULL on every other row: its point is
  there, or it is lost and `Engram.Workers.OrphanSweep` has the note indexed
  again.
  """
  use Ecto.Schema

  @primary_key {:point_id, Ecto.UUID, autogenerate: false}
  @foreign_key_type Ecto.UUID

  schema "chunk_points" do
    field :note_id, Ecto.UUID
    field :user_id, Ecto.UUID
    field :char_start, :integer
    field :char_end, :integer
    field :token_count, :integer
    field :slice_sum, :integer
    field :position, :integer
    field :member_fps, :binary
    field :context_hmac, :string
    field :no_point, :boolean
  end
end
