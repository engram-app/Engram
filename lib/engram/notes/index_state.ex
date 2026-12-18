defmodule Engram.Notes.IndexState do
  @moduledoc """
  The one writer of a note's embed bookkeeping onto `note_index_state` from
  application code (A9 step 1, dual write). Every code path that updates a
  bookkeeping column of `notes` (`NoteIndexState.mirrored/0`) calls `sync!/2`
  (or `update_all/3`, which does) in the same transaction, so the state row
  carries the value explicitly and no longer depends on the
  `notes_sync_index_state` trigger. The trigger stays in this release; the
  write below is guarded `IS DISTINCT FROM`, so after the trigger already
  mirrored the row it matches nothing and adds no row version.

  Reads stay on `notes`. The read switch and the write stop are the next
  release (T3), which turns `sync!/2` into direct state writes and drops the
  `notes` half.

  Values are copied from the `notes` row just written, so expression writes
  (compare-and-set stamps, `CASE` clears) mirror exactly what `notes` holds.
  Same clamps as `note_index_state_sync` (smallint and integer columns).
  """
  import Ecto.Query

  alias Engram.Repo

  # {column, SQL expression over `n` (the notes row), in the state column's type}
  @clamp16 "(CASE WHEN n.COL < -32768 THEN -32768 WHEN n.COL > 32767 THEN 32767 ELSE n.COL END)::smallint"
  @copied [
    :embed_retry_after,
    :embed_started_at,
    :rebuild_paid_at,
    :embed_budget_parked_at,
    :embed_budget_need,
    :embed_budget_next,
    :embed_budget_parked,
    :index_tier,
    :embed_model,
    :embed_started_by,
    :embed_hash,
    :dense_indexed_hash,
    :embed_started_hash,
    :payload_hash
  ]
  @smallint [:chunker_version, :keyword_version, :key_alias_version, :embed_crashes]

  @exprs Enum.map(@copied, &{&1, "n.#{&1}"}) ++
           Enum.map(@smallint, &{&1, String.replace(@clamp16, "COL", to_string(&1))}) ++
           [
             {:chunk_count,
              "(CASE WHEN n.chunk_count < -2147483648 THEN -2147483648 WHEN n.chunk_count > 2147483647 THEN 2147483647 ELSE n.chunk_count END)::integer"},
             {:vault_id, "n.vault_id"},
             {:note_live, "n.deleted_at IS NULL"}
           ]

  @set_sql Enum.map_join(@exprs, ", ", fn {c, e} -> "#{c} = #{e}" end)
  @cur_sql Enum.map_join(@exprs, ", ", fn {c, _} -> "s.#{c}" end)
  @new_sql Enum.map_join(@exprs, ", ", fn {_, e} -> e end)

  @sql "UPDATE note_index_state s SET #{@set_sql} FROM notes n " <>
         "WHERE n.id = s.note_id AND n.id = ANY($1::uuid[]) " <>
         "AND (#{@cur_sql}) IS DISTINCT FROM (#{@new_sql})"

  @doc "Columns of `notes` this module mirrors (for tests and the lint)."
  def columns, do: Enum.map(@exprs, &elem(&1, 0))

  @doc """
  Copies the bookkeeping of notes `ids` from `notes` to `note_index_state`.
  Call inside the transaction that wrote `notes`, after the write. Returns the
  number of state rows changed.
  """
  @spec sync!([Ecto.UUID.t()], module()) :: non_neg_integer()
  def sync!(ids, repo \\ Repo)
  def sync!([], _repo), do: 0

  def sync!(ids, repo) do
    ids |> Enum.uniq() |> Enum.map(&Ecto.UUID.dump!/1) |> then(&repo.query!(@sql, [&1])) |> Map.fetch!(:num_rows)
  end

  @doc """
  `repo.update_all(query, set: set)` on `Note` plus `sync!/2` of the rows it
  touched, when `set` names a bookkeeping column. Takes `Repo.update_all/2`'s
  argument shape, so a writer swaps the module name. Returns `{count, ids}`
  (callers that matched `{n, _}` keep working).
  """
  @spec update_all(Ecto.Queryable.t(), [set: keyword()], module()) ::
          {non_neg_integer(), [Ecto.UUID.t()]}
  def update_all(query, [set: set], repo \\ Repo) do
    {n, ids} = repo.update_all(select(query, [n], n.id), set: set)
    if Enum.any?(Keyword.keys(set), &(&1 in columns())), do: sync!(ids, repo)
    {n, ids}
  end
end
