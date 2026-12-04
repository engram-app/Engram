defmodule Engram.Notes.HardDelete do
  @moduledoc """
  The one note hard delete: removes note rows for good, with everything they
  own. `Engram.Workers.CleanupVault` (vault purge) and
  `Engram.Workers.TrashPurge` (expired trash) both delete notes through it.

  What goes where:

    * FK `ON DELETE CASCADE` from `notes`: chunks, chunk_points, note_attrs,
      note_index_state, note_bodies, note_revisions, note_links (as source),
      crdt_update_log, rebuild_manifest, embedding_cache.
    * Name terms (`name_terms`, no FK): already removed by the soft delete's
      `DeleteNoteIndex`; `Bookkeeping.Drain` sweeps any left for a gone note.
    * Revision blobs (`Storage.revision_key/4`, one per version, never shared
      by another note): their keys are read BEFORE the rows go, and deleted
      only after the transaction commits (`delete_blobs/1`), so a rollback
      never leaves a row naming a deleted blob.
    * Qdrant and keyword points: `Indexing.delete_note_index/2`, the existing
      per-note index delete, before the row delete (`purge_trashed/2`).

  Attachments are not owned by a note (they are rows of their own, keyed by
  path, with their own trash and `AttachmentBlobGC`), so nothing here touches
  them: two notes can embed one attachment.
  """
  import Ecto.Query

  alias Engram.Indexing
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Note, Revision}
  alias Engram.Repo
  alias Engram.Storage

  require Logger

  @doc """
  Deletes the notes `ids` (a list, or a query selecting ids) names, inside
  the caller's tenant transaction. Returns `{rows, blob_keys}`: the deleted
  rows as maps of `fields`, and the storage keys to pass to `delete_blobs/1`
  once the transaction commits. `opts` go to `Repo.delete_all/2`.
  """
  @spec delete_rows!([Ecto.UUID.t()] | Ecto.Query.t(), [atom()], keyword()) ::
          {[map()], [String.t()]}
  def delete_rows!(ids, fields \\ [:id], opts \\ [])

  def delete_rows!(%Ecto.Query{} = query, fields, opts),
    do: delete_rows!(Repo.all(query), fields, opts)

  def delete_rows!([], _fields, _opts), do: {[], []}

  def delete_rows!(ids, fields, opts) do
    blob_keys = blob_keys(ids)

    {_n, rows} =
      from(n in Note, where: n.id in type(^ids, {:array, Ecto.UUID}), select: map(n, ^fields))
      |> Repo.delete_all(opts)

    {rows, blob_keys}
  end

  @doc "Revision blob keys of the notes `ids` (a list, or a query selecting ids) names."
  @spec blob_keys([Ecto.UUID.t()] | Ecto.Query.t()) :: [String.t()]
  def blob_keys(ids) do
    Repo.all(
      from(r in Revision,
        where: r.note_id in subquery(id_query(ids)) and not is_nil(r.storage_key),
        select: r.storage_key
      )
    )
  end

  @doc """
  Best-effort post-commit blob delete (note versions here, attachment blobs
  in `CleanupVault`). A failure logs and leaves an orphan blob, never a row
  naming a missing blob.
  """
  @spec delete_blobs([String.t()]) :: :ok
  def delete_blobs(keys), do: Enum.each(keys, &delete_blob/1)

  @doc """
  Hard-deletes one trashed note if it is still trashed and was deleted
  before `cutoff`. Returns `:purged`, `:kept` (restored, younger than
  `cutoff`, or already gone) or `{:error, reason}` from the index delete
  (nothing deleted; safe to call again).

  Restore-safe: the index delete re-checks under the note's row lock
  (`trashed_only: true`, a restored note keeps its rows and is flagged for
  re-embed), and the row delete re-checks `deleted_at` under `FOR UPDATE`.
  """
  @spec purge_trashed(
          %{id: Ecto.UUID.t(), user_id: Ecto.UUID.t(), vault_id: Ecto.UUID.t()},
          DateTime.t()
        ) ::
          :purged | :kept | {:error, term()}
  def purge_trashed(%{id: id, user_id: user_id} = note, %DateTime{} = cutoff) do
    with :ok <- Indexing.delete_note_index(note, trashed_only: true) do
      {:ok, {rows, keys}} =
        Repo.with_tenant(user_id, fn ->
          from(n in user_trashed(cutoff),
            where: n.id == ^id,
            select: n.id,
            lock: "FOR UPDATE"
          )
          |> Repo.all()
          |> delete_rows!()
        end)

      :ok = delete_blobs(keys)
      if rows == [], do: :kept, else: :purged
    end
  end

  @doc """
  Notes a user trashed before `cutoff`: the purge's predicate, and the
  `notes_trashed_deleted_at` partial index's (keep the two in step).
  `content_hash <> ''` leaves out the tombstone a rename mints for the old
  path (`Notes.rename_note/5`, the folder rename cascade): a fresh row with
  `content_hash: ""` that nobody trashed. A user delete is an UPDATE that
  keeps the note's real hash. A NULL hash (a CRDT create whose content never
  landed) is left out too: kept, never purged.
  """
  @spec user_trashed(DateTime.t()) :: Ecto.Query.t()
  def user_trashed(%DateTime{} = cutoff) do
    from(n in Note,
      where:
        not is_nil(n.deleted_at) and n.kind == "note" and n.content_hash != "" and
          n.deleted_at < ^cutoff
    )
  end

  defp id_query(ids) when is_list(ids),
    do: from(n in Note, where: n.id in type(^ids, {:array, Ecto.UUID}), select: n.id)

  defp id_query(%Ecto.Query{} = query), do: query

  defp delete_blob(key) do
    case Storage.adapter().delete(key) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "hard delete: storage delete failed",
          Metadata.with_category(:warning, :oban,
            storage_key: key,
            reason: Metadata.safe_reason(reason)
          )
        )
    end
  rescue
    e ->
      Logger.warning(
        "hard delete: storage delete raised",
        Metadata.with_category(:warning, :oban, storage_key: key, reason: Metadata.safe_reason(e))
      )
  end
end
