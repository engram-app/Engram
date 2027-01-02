defmodule Engram.Notes.NoteIndexState do
  @moduledoc """
  A note's embed bookkeeping, 1:1 with `notes` (migration 20261026000000):
  hashes, version stamps, the crash guard, the Free bucket queue and the v5
  tier, same column names as `notes`, written only by the
  `notes_sync_index_state` trigger;
  nothing reads them until readers switch (the next release). Plus the
  note's chunk counters, written by the chunk writers and read as vault
  sums for BM25 avgdl and the point count.
  """
  use Ecto.Schema

  import Ecto.Query

  @primary_key {:note_id, :binary_id, autogenerate: false}
  schema "note_index_state" do
    field :user_id, :binary_id
    field :vault_id, :binary_id
    # The note's chunk counters (`Indexing.ChunkRows.recount!/1`), not
    # mirrored from `notes`.
    field :points, :integer, default: 0
    field :len_rows, :integer, default: 0
    field :len_sum, :integer, default: 0
    field :embed_retry_after, :utc_datetime_usec
    field :embed_started_at, :utc_datetime_usec
    field :rebuild_paid_at, :utc_datetime_usec
    field :embed_budget_parked_at, :utc_datetime_usec
    field :embed_budget_need, :integer
    field :embed_budget_next, :integer
    field :chunk_count, :integer
    field :chunker_version, :integer
    field :keyword_version, :integer
    field :key_alias_version, :integer
    field :embed_crashes, :integer
    field :embed_budget_parked, :boolean
    field :index_tier, :string
    field :embed_model, :string
    field :embed_started_by, :string
    field :embed_hash, :string
    field :dense_indexed_hash, :string
    field :embed_started_hash, :string
    field :payload_hash, :binary
    # The payload shape the points were last written with; NULL = baseline.
    # Not mirrored from `notes` (`Engram.Workers.ReconcileNotePayloads` stamps it).
    field :payload_version, :integer
    # `deleted_at IS NULL` of the note, kept by `note_index_state_sync`
    # (migration 20261103130000) for the narrow sweeps.
    field :note_live, :boolean
    # Narrow copy of the `note_bodies` sizes for `CrdtBloatSweep`, written by
    # the sweep for notes written since its last run, never by a save.
    field :content_bytes, :integer
    field :state_bytes, :integer
    field :has_state, :boolean
  end

  @doc "The mirrored columns, for comparing a state row to its note."
  def mirrored,
    do:
      __schema__(:fields) --
        [
          :note_id,
          :user_id,
          :points,
          :len_rows,
          :len_sum,
          :payload_version,
          :note_live,
          :content_bytes,
          :state_bytes,
          :has_state
        ]

  @doc """
  Live notes per vault: `%{vault_id, n, bytes}`, `bytes` the stored content
  ciphertext (tag included, as `NoteBody.byte_length(:content)`). From the
  narrow rows, never the wide `notes` heap: sizes as of the last
  `CrdtBloatSweep` (hourly), a NULL content ciphertext counts 0 bytes. The
  first binding has `vault_id`, so a caller can narrow it by vault.
  """
  @spec live_totals_by_vault() :: Ecto.Query.t()
  def live_totals_by_vault do
    from(s in __MODULE__,
      where: s.note_live,
      group_by: s.vault_id,
      select: %{
        vault_id: s.vault_id,
        n: count(),
        bytes: sum(s.content_bytes + ^Engram.Crypto.Envelope.tag_bytes())
      }
    )
  end
end
