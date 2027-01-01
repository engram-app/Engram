defmodule Engram.Notes.HardDelete do
  @moduledoc """
  The two ways a note's content leaves for good, sharing their pieces
  (`delete_revisions!/2`, `queue_blobs!/1`, `delete_blobs/1`):

    * `delete_rows!/3`, the row delete, for `Engram.Workers.CleanupVault`
      (vault purge). FK `ON DELETE CASCADE` from `notes` takes chunks,
      chunk_points, crdt_lineage_archive, note_attrs, note_index_state, note_bodies,
      note_revisions, note_links (as source), crdt_update_log,
      rebuild_manifest, embedding_cache.
    * `strip_batch/3` / `strip_trashed/2` / `strip_rows!/2`, the strip, for
      `Engram.Workers.TrashPurgeOwner` (trash past its window) and
      `Engram.Trash.Erase` (a user's "delete forever"): the same children
      deleted explicitly, the body emptied, and the row kept as a tombstone
      the catch-up feed serves forever, since the plugin applies a catch-up
      delete by path (docs/context/tombstone-shown-path-plugin-deletes-by-path.md).

  Both: revision blobs (`Storage.revision_key/4`, one per version, never
  shared by another note) are named by the delete of their rows itself, so a
  key `Engram.Workers.FinalizeRevision` commits meanwhile is not missed
  (#3325), and deleted only after commit (`delete_blobs/1`), so a rollback
  never leaves a row naming a deleted blob. The rows were the only record of
  the keys, so the transaction that deletes them queues a job naming them
  (`queue_blobs!/1`): a run killed or failing before the blobs are gone leaves
  that job to finish. Qdrant and keyword points go through
  `Indexing.delete_note_index/2`, the existing per-note index delete.

  Attachments are not owned by a note (rows of their own, keyed by path,
  with their own trash and `AttachmentBlobGC`), so nothing here touches
  them: two notes can embed one attachment.
  """
  import Ecto.Query

  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.Logger.Metadata
  alias Engram.Notes.{ChunkPoint, Note, NoteBody, Revision}
  alias Engram.Notes.IndexState
  alias Engram.Repo
  alias Engram.Search.NameTerms
  alias Engram.Storage
  alias Engram.Vector.Qdrant
  alias Engram.Workers.DeleteBlobs

  require Logger

  @doc """
  Deletes the notes `ids` (a list, or a query selecting ids) names, inside
  the caller's tenant transaction. Returns `{rows, blob_jobs}`: the deleted
  rows as maps of `fields`, and the jobs to pass to `delete_blobs/1` once the
  transaction commits. `opts` go to `Repo.delete_all/2`.
  """
  @spec delete_rows!([Ecto.UUID.t()] | Ecto.Query.t(), [atom()], keyword()) ::
          {[map()], [Oban.Job.t()]}
  def delete_rows!(ids, fields \\ [:id], opts \\ [])

  def delete_rows!(%Ecto.Query{} = query, fields, opts),
    do: delete_rows!(Repo.all(query), fields, opts)

  def delete_rows!([], _fields, _opts), do: {[], []}

  def delete_rows!(ids, fields, opts) do
    # Locked first, so no version can be added between the two deletes.
    ids =
      from(n in Note,
        where: n.id in type(^ids, {:array, Ecto.UUID}),
        order_by: n.id,
        select: n.id,
        lock: "FOR UPDATE"
      )
      |> Repo.all(opts)

    blob_keys = delete_revisions!(ids, opts)

    {_n, rows} =
      from(n in Note, where: n.id in type(^ids, {:array, Ecto.UUID}), select: map(n, ^fields))
      |> Repo.delete_all(opts)

    {rows, queue_blobs!(blob_keys)}
  end

  # Deletes the versions of the notes `note_ids`, whose row locks the caller
  # holds, and returns their blob keys for `queue_blobs!/1`.
  #
  # The keys come from the DELETE, not a read before it: it waits for a
  # `FinalizeRevision` in flight and returns the key that run committed.
  #
  # That job stores the blob before it writes the key, so a version still
  # pending may have one too (its key write timed out behind this delete, or
  # was lost). Its key is known from the row. Queued but not returned: the
  # caller deletes what it gets at once, and an upload still in flight would
  # land after that.
  defp delete_revisions!(note_ids, opts \\ []) do
    {_n, rows} =
      from(r in Revision,
        where: r.note_id in type(^note_ids, {:array, Ecto.UUID}),
        select: %{
          key: r.storage_key,
          pending?: not is_nil(r.pending_ciphertext),
          ids: {r.user_id, r.vault_id, r.note_id, r.id}
        }
      )
      |> Repo.delete_all(opts)

    _ =
      queue_blobs!(
        for %{key: nil, pending?: true, ids: {user_id, vault_id, note_id, id}} <- rows,
            do: Storage.revision_key(user_id, vault_id, note_id, id)
      )

    for %{key: key} when is_binary(key) <- rows, do: key
  end

  # Longer than the callers can still be on it: a hung S3 call is about 300 s
  # of retries, and the purge jobs time out at 5 min.
  @blob_job_delay_s 600

  @doc """
  Queues the delete of the blobs `keys`, inside the transaction that deletes
  the rows naming them, so either both happen or neither. The job waits
  `@blob_job_delay_s`: `delete_blobs/1` normally does its work right after the
  commit.
  """
  @spec queue_blobs!([String.t()]) :: [Oban.Job.t()]
  def queue_blobs!(keys) do
    keys
    |> Enum.uniq()
    |> Enum.chunk_every(Storage.delete_keys_max())
    |> Enum.map(&Oban.insert!(DeleteBlobs.new(%{keys: &1}, schedule_in: @blob_job_delay_s)))
  end

  @doc """
  Deletes the blobs `queue_blobs!/1` queued, after its transaction committed,
  and drops each job whose blobs are all gone. A failure logs and leaves the
  job to retry.
  """
  @spec delete_blobs([Oban.Job.t()]) :: :ok
  def delete_blobs(jobs), do: Enum.each(jobs, &delete_job_blobs/1)

  @doc """
  Strips one trashed note if it is still trashed and was deleted before
  `cutoff`: its content and everything derived from it go, and the `notes`
  row stays as a tombstone in the catch-up feed (`strip_rows!/1`). Returns
  `:stripped`, `:kept` (restored, younger than `cutoff`, already stripped
  or gone) or `{:error, reason}` from the index delete (nothing changed;
  safe to call again).

  Restore-safe: the index delete re-checks under the note's row lock
  (`trashed_only: true`, a restored note keeps its rows and is flagged for
  re-embed), and the strip re-checks `deleted_at` under `FOR UPDATE`.
  """
  @spec strip_trashed(
          %{id: Ecto.UUID.t(), user_id: Ecto.UUID.t(), vault_id: Ecto.UUID.t()},
          DateTime.t()
        ) :: :stripped | :kept | {:error, term()}
  def strip_trashed(%{id: id, user_id: user_id} = note, %DateTime{} = cutoff) do
    with :ok <- Indexing.delete_note_index(note, trashed_only: true) do
      {:ok, {ids, blob_jobs}} =
        Repo.with_tenant(user_id, fn ->
          from(n in user_trashed(cutoff), where: n.id == ^id, select: n.id, lock: "FOR UPDATE")
          |> Repo.all()
          |> then(&strip_rows!(user_id, &1))
        end)

      :ok = delete_blobs(blob_jobs)
      if ids == [], do: :kept, else: :stripped
    end
  end

  @doc """
  `strip_trashed/2` for many of one owner's notes in ONE transaction. Returns
  `{stripped_ids, failed}`, `failed` being `{note, reason}` for each index
  delete that failed (that note is untouched). Notes in neither were kept.
  Raises, with nothing stripped, if any note's strip raises.

  Only notes that still have `chunk_points` rows get an index delete:
  those rows go only after the note's points did, when it was trashed or
  after its wait (`Engram.Indexing.TrashedVectors`): no rows, no points.
  """
  @spec strip_batch(Ecto.UUID.t(), [map()], DateTime.t()) ::
          {[Ecto.UUID.t()], [{map(), term()}]}
  def strip_batch(user_id, notes, %DateTime{} = cutoff) do
    failed = delete_leftover_index(user_id, notes)
    failed_ids = MapSet.new(failed, fn {note, _reason} -> note.id end)
    ids = for n <- notes, not MapSet.member?(failed_ids, n.id), do: n.id

    {:ok, {stripped, blob_jobs}} =
      Repo.with_tenant(user_id, fn ->
        from(n in user_trashed(cutoff),
          where: n.id in ^ids,
          order_by: n.id,
          select: n.id,
          lock: "FOR UPDATE"
        )
        |> Repo.all()
        |> then(&strip_rows!(user_id, &1))
      end)

    :ok = delete_blobs(blob_jobs)
    {stripped, failed}
  end

  @typedoc "What `strip_isolated/3` did with a batch."
  @type isolated :: %{
          stripped: non_neg_integer(),
          kept: non_neg_integer(),
          failed: [{map(), term()}],
          raised: [{map(), term()}],
          outage?: boolean()
        }

  @doc """
  `strip_batch/3`, but one bad note does not hold the others: when the batch
  raises (and so rolls back), its notes are stripped one at a time. `failed`
  are the notes whose index delete failed, `raised` those that raised alone;
  both are untouched and still in the trash. `outage?`: the vector store is
  down, so the notes after the one that found out were not tried.
  """
  @spec strip_isolated(Ecto.UUID.t(), [map()], DateTime.t()) :: isolated()
  def strip_isolated(_user_id, [], _cutoff), do: isolated(0, 0, [], [])

  def strip_isolated(user_id, notes, %DateTime{} = cutoff) do
    {stripped, failed} = strip_batch(user_id, notes, cutoff)
    count = length(stripped)
    isolated(count, length(notes) - count - length(failed), failed, [])
  rescue
    _error -> strip_each(notes, cutoff, isolated(0, 0, [], []))
  catch
    :exit, _reason -> strip_each(notes, cutoff, isolated(0, 0, [], []))
  end

  defp isolated(stripped, kept, failed, raised) do
    outage? = Enum.any?(failed, fn {_note, reason} -> index_outage?(reason) end)
    %{stripped: stripped, kept: kept, failed: failed, raised: raised, outage?: outage?}
  end

  defp strip_each([], _cutoff, acc), do: acc

  defp strip_each([note | rest] = notes, cutoff, acc) do
    case strip_alone(note, cutoff) do
      {:error, reason} ->
        # Each further try can wait out a full timeout, so the rest fail untried.
        if index_outage?(reason) do
          %{acc | failed: Enum.map(notes, &{&1, reason}) ++ acc.failed, outage?: true}
        else
          strip_each(rest, cutoff, %{acc | failed: [{note, reason} | acc.failed]})
        end

      {:raised, error} ->
        strip_each(rest, cutoff, %{acc | raised: [{note, error} | acc.raised]})

      stripped_or_kept ->
        strip_each(rest, cutoff, Map.update!(acc, stripped_or_kept, &(&1 + 1)))
    end
  end

  defp strip_alone(note, cutoff) do
    strip_trashed(note, cutoff)
  rescue
    e -> {:raised, e}
  catch
    :exit, reason -> {:raised, reason}
  end

  defp delete_leftover_index(user_id, notes) do
    ids = Enum.map(notes, & &1.id)

    {:ok, indexed} =
      Repo.with_tenant(user_id, fn ->
        from(p in ChunkPoint, where: p.note_id in ^ids, distinct: true, select: p.note_id)
        |> Repo.all()
      end)

    notes |> Enum.filter(&(&1.id in indexed)) |> delete_index([])
  end

  # An outage fails the rest untried: each try can wait out a full timeout.
  defp delete_index([], failed), do: failed

  defp delete_index([note | rest], failed) do
    case Indexing.delete_note_index(note, trashed_only: true) do
      :ok ->
        delete_index(rest, failed)

      {:error, reason} ->
        if index_outage?(reason),
          do: Enum.map([note | rest], &{&1, reason}) ++ failed,
          else: delete_index(rest, [{note, reason} | failed])
    end
  end

  @doc "Whether a failed index delete means the vector store is down or refusing, not this note."
  @spec index_outage?(term()) :: boolean()
  def index_outage?(reason) when reason in [:qdrant_backpressure, :qdrant_wait_timeout], do: true
  def index_outage?(reason), do: Qdrant.transient_error?(reason)

  # Child rows keyed by `note_id` that a strip deletes (a row delete
  # cascades them), besides `note_revisions` (`delete_revisions!/2`). Not
  # `note_index_state` and `note_bodies`: every note has one of each (the
  # bookkeeping canary reports a note without them and the fills re-create
  # them), so they are emptied instead.
  @children [
    {"note_attrs", :note_id},
    {"crdt_update_log", :note_id},
    {"note_links", :source_note_id},
    {"rebuild_manifest", :note_id},
    {"embedding_cache", :note_id},
    {"chunk_points", :note_id},
    {"crdt_lineage_archive", :note_id}
  ]

  @doc "The `{table, column}` pairs whose rows a strip deletes. For the test that no table is missed."
  @spec stripped_children() :: [{String.t(), atom()}]
  def stripped_children, do: @children

  # Everything on `notes` a strip clears. Kept, unchanged: what the catch-up
  # delete reads (id, user, vault, kind, seq, deleted_at, the frozen path,
  # the name and folder ref the shown path is derived from), and title and
  # tags, which the shape CHECK requires on every note. `seq` is not bumped:
  # see `Engram.Workers.TrashPurgeOwner`.
  @strip [
    content_hash: "",
    content_nonce: nil,
    crdt_state_nonce: nil,
    crdt_head: nil,
    delete_op_id: nil,
    tags_hmac: [],
    type_ciphertext: nil,
    type_nonce: nil,
    type_hmac: nil,
    description_ciphertext: nil,
    description_nonce: nil,
    resource_ciphertext: nil,
    resource_nonce: nil,
    embed_hash: nil,
    dense_indexed_hash: nil
  ]

  @doc """
  Strips the notes `ids` inside the caller's tenant transaction, which must
  hold their row locks: deletes their child rows and name terms, empties
  their body, and clears their content columns (`content_hash: ""` takes
  them out of `user_trashed/1`, so a strip is never repeated). Returns
  `{ids, blob_jobs}`, the jobs for `delete_blobs/1` after commit.
  """
  @spec strip_rows!(Ecto.UUID.t(), [Ecto.UUID.t()]) :: {[Ecto.UUID.t()], [Oban.Job.t()]}
  def strip_rows!(_user_id, []), do: {[], []}

  def strip_rows!(user_id, ids) do
    blob_keys = delete_revisions!(ids)

    for {table, key} <- @children do
      from(r in table, where: field(r, ^key) in type(^ids, {:array, Ecto.UUID}))
      |> Repo.delete_all()
    end

    _ = ChunkRows.recount!(ids)
    for id <- ids, do: :ok = NameTerms.on_note_deleted(user_id, id)

    empty = Enum.map(NoteBody.body_fields(), &{&1, nil})
    _ = NoteBody.put!(Enum.map(ids, &{&1, empty}))

    {_, _} =
      from(n in Note, where: n.id in type(^ids, {:array, Ecto.UUID}) and n.kind == "note")
      |> IndexState.update_all(set: @strip)

    {ids, queue_blobs!(blob_keys)}
  end

  @doc """
  Notes a user trashed: the purge's predicate, and the partial predicate of
  `notes_trashed_user_deleted_at` (keep the two in step).
  `content_hash <> ''` leaves out the tombstone a rename mints for the old
  path (`Notes.rename_note/5`, the folder rename cascade):
  a fresh row with `content_hash: ""` that nobody trashed. A user delete is
  an UPDATE that keeps the note's real hash. A NULL hash (a CRDT create
  whose content never landed) is left out too: kept, never purged.
  """
  @spec user_trashed() :: Ecto.Query.t()
  def user_trashed, do: only_trashed(Note)

  @doc "`user_trashed/0` trashed before `cutoff`."
  @spec user_trashed(DateTime.t()) :: Ecto.Query.t()
  def user_trashed(%DateTime{} = cutoff),
    do: where(user_trashed(), [n], n.deleted_at < ^cutoff)

  @doc "The rows of `query` (notes, e.g. `Notes.scoped/2`) that `user_trashed/0` covers."
  @spec only_trashed(Ecto.Queryable.t()) :: Ecto.Query.t()
  def only_trashed(query) do
    from(n in query,
      where: not is_nil(n.deleted_at) and n.kind == "note" and n.content_hash != ""
    )
  end

  defp delete_job_blobs(%Oban.Job{args: %{keys: keys}} = job) do
    case Storage.delete_keys(keys) do
      {_gone, []} -> Oban.delete_job(job)
      {_gone, [{_key, reason} | _] = failed} -> log_blobs_left("failed", length(failed), reason)
    end
  rescue
    e -> log_blobs_left("raised", length(keys), e)
  catch
    :exit, reason -> log_blobs_left("exited", length(keys), reason)
  end

  # Counts only: `RedactFilter` scrubs storage keys, the job holds them.
  defp log_blobs_left(how, count, reason) do
    Logger.warning(
      "hard delete: storage delete #{how}, left to its retry job",
      Metadata.with_category(:warning, :oban,
        key_count: count,
        reason: Metadata.safe_reason(reason)
      )
    )
  end
end
