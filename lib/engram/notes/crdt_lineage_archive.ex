defmodule Engram.Notes.CrdtLineageArchive do
  @moduledoc """
  A note's Yjs state as it was when `Engram.Notes.CrdtCompaction` replaced it
  with a rebuilt lineage: `generation` is the generation this state WAS. A
  device still holding that lineage rebases its unsynced edits against it
  (`CrdtCompaction.rebase/5`). Purged after `expires_at`.

  Encrypted exactly like the note's `crdt_state` and its tail rows
  (`Crypto.encrypt_crdt_state/3`, AAD bound to the note), so a DEK rotation
  rewraps it beside them (`UserDekRotation`).
  """
  use Ecto.Schema

  @primary_key false
  schema "crdt_lineage_archive" do
    field :note_id, Ecto.UUID, primary_key: true
    field :generation, :integer, primary_key: true
    field :user_id, Ecto.UUID
    field :vault_id, Ecto.UUID
    field :state_ciphertext, :binary, redact: true
    field :state_nonce, :binary
    field :inserted_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
  end
end
