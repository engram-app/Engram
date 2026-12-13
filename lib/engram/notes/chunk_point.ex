defmodule Engram.Notes.ChunkPoint do
  @moduledoc """
  One row per Qdrant point: what search shows for a hit (Task 11, lean
  table, notes-chunks-hyperopt 2.4/2.4b): the only table of chunk rows
  since step 3 of retiring `chunks`; read by search (`Notes.search_hits_by_qdrant_points/2`).

  `slice_sum` is the keyed checksum of the chunk's display text (`Indexing.text_sum/2`);
  search re-derives a small note's chunk from its content and checks it.
  `display_ct` holds the text and heading in ONE envelope
  (`Crypto.encrypt_chunk_text/4`) on rows indexed before it stopped being
  written (search re-derives every note's chunk now); a contract release
  drops it. `member_fps`: a merged point's member
  fingerprints, 8-byte prefixes concatenated.

  `context_hmac`: the chunk-reuse fingerprint (`Engram.Indexing.ChunkRows`
  clears and re-keys it). A row copied from the legacy `chunks` table (R4's
  copy, or `Engram.Release.ChunksContract` on an install whose copy was
  still open) carries none.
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
    field :display_ct, :binary, redact: true
    field :context_hmac, :string
  end
end
