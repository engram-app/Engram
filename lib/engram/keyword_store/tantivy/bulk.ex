defmodule Engram.KeywordStore.Tantivy.Bulk do
  @moduledoc """
  Pushes notes straight to kwsearch's bulk endpoint (`POST /bulk`): the
  first load of existing notes and every reconcile repair (search storage
  roadmap P2 task 5). Never through `keyword_feed` (security F2, Todd
  2026-11-26): a full backfill leaves the feed exactly as it was.

  ## Ordering against live traffic

  A batch is read and pushed later, while the feed keeps applying edits and
  deletes, so each note is read the way a feed pass writes:

    * the note rows are locked (`ChunkRows.lock_notes!/1`, the index pass's
      lock order) and each note takes the next `keyword_stamp_seq` stamp under
      that lock, then its chunk rows and content are read in the same
      transaction. A pass that committed before the lock is in the read with
      a lower stamp; one after it waits for the lock and takes a higher
      stamp. So the batch's stamp orders it against every feed op of the
      note, and kwsearch drops a batch note older than the note's applied
      stamp (`Shard::bulk`), deletes included.
    * the batch carries `xmax` of the reading snapshot (feed marker expiry)
      and its age on this node's monotonic clock (no wall clock crosses
      hosts): kwsearch refuses a batch older than an hour, the time it keeps
      a note's applied stamp after the feed no longer needs it, and asks
      again under its shard lock.
    * a user or vault deleted after the read is dropped against its
      tombstone in kwsearch.

  A note that is gone or trashed when read is pushed with an empty point set
  (the reconcile's orphan repair); one never seen anywhere is skipped. A
  chunk row that matches none of the note's chunks is covered by the text no
  row matched (`Indexing.keyword_docs/3`) and marked, so the note's next pass
  feeds it its own text (`ChunkRows.mark_covered!/3`); an edited note's stays
  in `keep` with no doc until its own pass. `Tantivy.Unmatched` counts both.
  Every query runs in `Repo.with_tenant/2` for the batch's user (security F7).
  """

  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Client
  alias Engram.KeywordStore.Tantivy.Unmatched
  alias Engram.Logger.Metadata
  alias Engram.Notes
  alias Engram.Notes.Location
  alias Engram.Notes.Note
  alias Engram.Repo

  require Logger

  # One request's body budget and note count (kwsearch caps at 64 MiB and
  # 1,000 notes); a note bigger than the budget goes alone, in parts.
  @batch_bytes 2_000_000
  @batch_notes 500

  @type counts :: %{
          applied: non_neg_integer(),
          stale: non_neg_integer(),
          tomb: non_neg_integer(),
          skipped: non_neg_integer()
        }

  @doc """
  Reads `note_ids` of `user` under their locks and pushes them. `vaults`
  maps a note id to its vault for notes that may be gone from Postgres (from
  kwsearch's listing), so their docs can be removed. `gen`: the kwsearch
  index generation the batches load (`Engram.KeywordStore.Tantivy.Gens`).
  """
  @spec push(map(), [String.t()], %{String.t() => String.t()}, pos_integer()) ::
          {:ok, counts()} | {:error, term()}
  def push(user, note_ids, vaults \\ %{}, gen \\ 1)

  def push(_user, [], _vaults, _gen), do: {:ok, %{applied: 0, stale: 0, tomb: 0, skipped: 0}}

  def push(user, note_ids, vaults, gen) do
    user_id = to_string(user.id)
    read_at = System.monotonic_time(:millisecond)
    read = read(user_id, note_ids)
    read = %{read | notes: decrypted(user, read.notes)}

    {notes, skipped} =
      Enum.reduce(note_ids, {[], 0}, fn id, {acc, skipped} ->
        case note(user, read, id, vaults, gen) do
          {:ok, n} -> {[n | acc], skipped}
          :skip -> {acc, skipped + 1}
        end
      end)

    # Before the push: a crash in between costs a needless re-send, the other
    # order would leave covering text that no pass ever replaces. A note that
    # changed since the read is skipped for the same reason; the next walk
    # reads it again.
    {notes, changed} = Enum.split_with(notes, &(mark_covered(user_id, &1, read) == :ok))
    skipped = skipped + length(changed)
    :ok = report_unmatched(user, notes, read.notes)

    notes
    |> Enum.reverse()
    |> Enum.flat_map(&parts/1)
    |> batches()
    |> Enum.reduce_while({:ok, %{applied: 0, stale: 0, tomb: 0, skipped: skipped}}, fn batch,
                                                                                       {:ok, acc} ->
      case Client.bulk(user_id, System.monotonic_time(:millisecond) - read_at, batch, gen) do
        {:ok, got} ->
          {:cont, {:ok, add(acc, got)}}

        # Over kwsearch's body cap (a note of millions of chunks): its notes
        # are skipped and counted, never a halt of the user's walk; a later
        # part of a skipped note applies nothing (`cont`).
        {:error, {:kwsearch_status, 413}} ->
          {:cont, {:ok, %{acc | skipped: acc.skipped + length(batch)}}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp report_unmatched(user, notes, decrypted) do
    Unmatched.report(
      user,
      for %{note: id, unmatched: n} when n > 0 <- notes do
        {:ok, note} = Map.fetch!(decrypted, id)
        {note, n}
      end
    )
  end

  @doc """
  Marks, among `note_ids` of `user`, the notes with a covered row that has no
  mark yet: an older release covered it (`Engram.DataMigrations.KeywordMarks`).
  Pushes nothing. `edited`: notes with a row that matches nothing because
  their own index pass is due; `left`: the ids that could not be read, or
  that changed since the read. `read`: a `read/2` already done, for the tests.
  """
  @spec mark(map(), [String.t()], map() | nil) :: %{
          marked: non_neg_integer(),
          edited: non_neg_integer(),
          left: [String.t()]
        }
  def mark(user, note_ids, read \\ nil) do
    user_id = to_string(user.id)
    read = read || read(user_id, note_ids)
    read = %{read | notes: decrypted(user, read.notes)}
    found = Enum.group_by(note_ids, &mark_note(user, &1, read))

    %{
      marked: length(Map.get(found, :marked, [])),
      edited: length(Map.get(found, :edited, [])),
      left: Map.get(found, :left, [])
    }
  end

  defp mark_note(user, id, read) do
    rows = Map.get(read.rows, id, [])

    with {:ok, decrypted} <- Map.fetch(read.notes, id),
         {:ok, note} <- decrypted,
         {:ok, docs, _key} <- docs(note, user, rows) do
      sums = Map.new(rows, fn {_hmac, point, _place, sum} -> {point, sum} end)
      covered = for %{id: point, covered: true} <- docs, do: point
      unmarked? = Enum.any?(covered, &(not ChunkRows.refeeds?(Map.fetch!(sums, &1))))

      cond do
        not unmarked? and length(docs) < length(rows) -> :edited
        not unmarked? -> :fine
        mark_covered(to_string(user.id), %{note: id, covered: covered}, read) == :ok -> :marked
        true -> :left
      end
    else
      # Gone or trashed.
      :error -> :fine
      _unreadable -> :left
    end
  end

  # One update per note with a covered row (none, for almost every note).
  defp mark_covered(_user_id, %{covered: []}, _read), do: :ok

  defp mark_covered(user_id, %{note: id, covered: covered}, read) do
    {:ok, note} = Map.fetch!(read.notes, id)
    sums = Map.new(Map.fetch!(read.rows, id), fn {_hmac, point, _place, sum} -> {point, sum} end)
    ChunkRows.mark_covered!(user_id, note, Enum.map(covered, &{&1, Map.fetch!(sums, &1)}))
  end

  @doc """
  The locked read: per note its stamp, its live row (nil when gone or
  trashed) and its stored point rows, plus the snapshot xmax. Public for the
  ordering tests.
  """
  @spec read(String.t(), [String.t()]) :: %{
          xmax: non_neg_integer(),
          stamps: %{String.t() => pos_integer()},
          notes: %{String.t() => Note.t()},
          rows: %{String.t() => list()}
        }
  def read(user_id, note_ids) do
    {:ok, read} =
      Repo.with_tenant(user_id, fn ->
        :ok = ChunkRows.lock_notes!(note_ids)

        %{rows: [[xmax]]} =
          Repo.query!("SELECT pg_snapshot_xmax(pg_current_snapshot())::text", [])

        %{rows: stamps} =
          Repo.query!("SELECT nextval('keyword_stamp_seq') FROM generate_series(1, $1)", [
            length(note_ids)
          ])

        notes = Notes.live_notes_for_worker(note_ids, user_id)

        %{
          xmax: String.to_integer(xmax),
          stamps: Map.new(Enum.zip(note_ids, List.flatten(stamps))),
          notes: Map.new(notes, &{&1.id, &1}),
          rows: Indexing.stored_rows_by_note(user_id, note_ids)
        }
      end)

    read
  end

  defp note(user, read, id, vaults, gen) do
    base = %{note: id, stamp: Map.fetch!(read.stamps, id), xmax: read.xmax}

    case Map.fetch(read.notes, id) do
      {:ok, decrypted} -> live(user, id, decrypted, Map.get(read.rows, id, []), base, gen)
      # Gone or trashed: its docs go, if kwsearch says where they are.
      :error -> gone(Map.get(vaults, id), base)
    end
  end

  # The batch's live notes decrypted, `%{id => {:ok, note} | error}`. A note
  # with no stored path (release N's keyless shape) gets its derived path
  # (`Location.decrypt_located/3`, one chain read for the batch), as the
  # index workers read it: its chunks are parsed by that path (Engram#3021).
  defp decrypted(user, notes) do
    rows = Map.values(notes)

    rows
    |> Enum.zip(Location.decrypt_located(user, rows, :keyless))
    |> Map.new(fn {note, result} -> {note.id, result} end)
  end

  defp gone(nil, _base), do: :skip

  defp gone(vault, base),
    do: {:ok, Map.merge(base, %{vault: vault, keep: [], docs: [], unmatched: 0, covered: []})}

  defp live(user, id, decrypted, rows, base, gen) do
    keep = Enum.map(rows, &elem(&1, 1))

    with {:ok, note} <- decrypted,
         {:ok, docs, key} <- docs(note, user, rows) do
      {:ok,
       Map.merge(base, %{
         vault: note.vault_id,
         keep: keep,
         covered: for(%{id: point, covered: true} <- docs, do: point),
         unmatched: length(keep) - Enum.count(docs, &(not is_map_key(&1, :covered))),
         docs: Tantivy.feed_terms(docs, for_gen(key, gen))
       })}
    else
      other ->
        # Skipped, not pushed half-read: the next reconcile walk retries it.
        Logger.warning(
          "keyword bulk: note skipped",
          Metadata.with_category(:warning, :search,
            user_id: user.id,
            note_id: id,
            reason: Metadata.safe_reason(other)
          )
        )

        :skip
    end
  end

  # The batch fills one generation, so its docs carry that generation's
  # tokens and format alone (`Tantivy.feed_terms/2`): today's v1 column for
  # gen 1 (rollback depends on it), v2 with word pairs and its script stems
  # from gen 2 on.
  defp for_gen(nil, _gen), do: nil
  defp for_gen(key, gen), do: %{key | gens: [gen]}

  # A note with no chunk rows has no docs, whatever its content: nothing
  # to parse. One whose path did not derive (a broken folder chain) cannot
  # be chunked the way its rows were, so it is skipped and counted, never a
  # crash of the whole walk: a skipped walk never says rebuilt, and the next
  # one retries it.
  defp docs(_note, _user, []), do: {:ok, [], nil}
  defp docs(%{path: nil}, _user, _rows), do: {:error, :no_path}
  defp docs(note, user, rows), do: Indexing.keyword_docs(note, user, rows)

  # A note as request parts at one stamp: the first names the full point
  # set, the rest (`cont`) only add docs on top of it, so a huge note's point
  # set is sent once (review L7).
  defp parts(%{docs: docs} = n) do
    head = %{
      vault: n.vault,
      note: n.note,
      stamp: n.stamp,
      xmax: n.xmax,
      keep_b64: Client.encode_ids(n.keep)
    }

    docs
    |> Enum.map(fn {id, terms} -> %{point: id, terms_b64: Base.encode64(terms)} end)
    |> Enum.chunk_while(
      {[], byte_size(head.keep_b64)},
      fn doc, {acc, bytes} ->
        size = byte_size(doc.terms_b64) + 64

        if acc != [] and bytes + size > @batch_bytes,
          do: {:cont, Enum.reverse(acc), {[doc], byte_size(head.keep_b64) + size}},
          else: {:cont, {[doc | acc], bytes + size}}
      end,
      fn {acc, _} -> {:cont, Enum.reverse(acc), nil} end
    )
    |> Enum.with_index(fn docs, i ->
      if i == 0,
        do: Map.put(head, :docs, docs),
        else: %{head | keep_b64: ""} |> Map.merge(%{docs: docs, cont: true})
    end)
  end

  defp batches(parts) do
    Enum.chunk_while(
      parts,
      {[], 0},
      fn part, {acc, bytes} ->
        size = size(part)

        if acc != [] and (bytes + size > @batch_bytes or length(acc) >= @batch_notes),
          do: {:cont, Enum.reverse(acc), {[part], size}},
          else: {:cont, {[part | acc], bytes + size}}
      end,
      fn
        {[], _} -> {:cont, nil}
        {acc, _} -> {:cont, Enum.reverse(acc), nil}
      end
    )
  end

  defp size(part),
    do:
      byte_size(part.keep_b64) + Enum.reduce(part.docs, 200, &(&2 + byte_size(&1.terms_b64) + 64))

  defp add(acc, got) do
    %{
      acc
      | applied: acc.applied + Map.get(got, "applied", 0),
        stale: acc.stale + Map.get(got, "stale", 0),
        tomb: acc.tomb + Map.get(got, "tomb", 0)
    }
  end
end
