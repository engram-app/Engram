defmodule Engram.Notes.IndexState do
  @moduledoc """
  The one writer of a note's embed bookkeeping onto `note_index_state` from
  application code (A9 step 1, dual write). Every code path that updates a
  bookkeeping column of `notes` (`NoteIndexState.mirrored/0`) goes through
  `update_all/3` or `mirror/3`, which write `notes` and the state row in one
  transaction, so the state row carries the value explicitly and no longer
  depends on the `notes_sync_index_state` trigger. A writer already inside
  its tenant transaction may call `sync!/2` after its write instead.

  The copy is the trigger's own SQL function (`note_index_state_sync`, the
  one the `NoteIndexState` backfill calls too), so the column mapping and its
  smallint/integer clamps live once, in SQL. It upserts (a note with no state
  row gets one) and is guarded `IS DISTINCT FROM`: after the trigger already
  mirrored the row it adds no row version.

  Reads stay on `notes`. The read switch and the write stop are the next
  release (T3), which turns `sync!/2` into direct state writes and drops the
  `notes` half.
  """
  import Ecto.Query

  alias Engram.Notes.NoteIndexState
  alias Engram.Repo

  @sql """
  SELECT note_index_state_sync(n, true) FROM notes n
  WHERE n.id = ANY($1::uuid[]) AND n.kind = 'note'
  """

  @doc "Columns of `notes` whose write must reach `note_index_state`."
  def columns, do: NoteIndexState.mirrored()

  @doc """
  Copies the bookkeeping of notes `ids` from `notes` to `note_index_state`.
  Call inside the transaction that wrote `notes`, after the write; outside
  one, use `mirror/3`.
  """
  @spec sync!([Ecto.UUID.t()], module()) :: :ok
  def sync!(ids, repo \\ Repo)
  def sync!([], _repo), do: :ok

  def sync!(ids, repo) do
    _ = repo.query!(@sql, [ids |> Enum.uniq() |> Enum.map(&Ecto.UUID.dump!/1)])
    :ok
  end

  @doc """
  Runs `write` (an UPDATE of `notes`) and `sync!/2` of the note ids
  `ids_of` picks from its result, in one transaction: a crash or a failed
  copy between the two leaves neither. Inside a caller's transaction this
  joins it (no BEGIN); outside one (the maintenance pool's cross-tenant
  sweeps) it is the transaction. Returns `write`'s result.
  """
  @spec mirror(module(), (-> result), (result -> [Ecto.UUID.t()])) :: result when result: var
  def mirror(repo, write, ids_of) do
    {:ok, result} =
      repo.transaction(fn ->
        result = write.()
        :ok = sync!(ids_of.(result), repo)
        result
      end)

    result
  end

  @doc """
  `repo.update_all(query, set: set)` on `Note`, and when `set` names a
  bookkeeping column the state row's copy in the SAME statement: a
  data-modifying CTE whose RETURNING row (the whole `notes` row, written
  values included) goes through the same `note_index_state_sync` function.
  One round trip, atomic, so a writer keeps its query count. Takes
  `Repo.update_all/2`'s argument shape, so a writer swaps the module name.
  Returns `{count, ids}` (callers that matched `{n, _}` keep working).
  """
  @spec update_all(Ecto.Queryable.t(), [set: keyword()], module()) ::
          {non_neg_integer(), [Ecto.UUID.t()]}
  def update_all(query, [set: set], repo \\ Repo) do
    if Enum.any?(Keyword.keys(set), &(&1 in columns())),
      do: cte_update(query, set, repo),
      else: repo.update_all(select(query, [n], n.id), set: set)
  end

  defp cte_update(query, set, repo) do
    {sql, params} = repo.to_sql(:update_all, query |> select([n], n.id) |> update([n], set: ^set))
    returning = ~s(RETURNING n0."id")
    true = String.ends_with?(sql, returning)
    update_sql = String.replace_suffix(sql, returning, "RETURNING n0.*")

    wrapped =
      "WITH u AS (" <>
        update_sql <>
        ") SELECT u.id FROM u LEFT JOIN LATERAL " <>
        "(SELECT note_index_state_sync(ROW(u.*)::public.notes, true) WHERE u.kind = 'note') f ON true"

    %{rows: rows} = repo.query!(wrapped, params)
    ids = Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
    {length(ids), ids}
  end
end
