defmodule Engram.Crypto.RowFormat do
  @moduledoc """
  The format a row's envelopes are sealed in (`dek_version`: bound to the row
  id, or legacy with no binding), for a write that rewrites only SOME of its
  columns. One envelope sealed the other way makes the row unreadable.

  A row read earlier may have been upgraded since (an edit, an upload,
  `AadRebind`), so a writer cannot take the version from it. The path and
  folder builders take this struct, made only here:

    * `fresh/1`: a row this statement creates or rewrites whole, or one read
      as bound. A bound row never goes back, so it needs no second read.
    * `lock/2`: any rows. The legacy ones are read again `FOR NO KEY UPDATE`,
      one statement for the batch, none when there is none. That still waits
      for, and holds off, an upgrade (`AadRebind` takes `FOR UPDATE`, every
      other one is an `UPDATE`). It lets typing pass: an insert into
      `crdt_update_log` takes `FOR KEY SHARE` on its note.

  Call `lock/2` inside the write's tenant transaction, after the vault lock
  (`Vaults.lock_seq!/1` or `next_seq!/1`): vault before rows, as every writer.
  """
  import Ecto.Query, only: [from: 2]

  alias Engram.{Crypto, Repo}

  @enforce_keys [:id, :dek_version]
  defstruct @enforce_keys

  @type t :: %__MODULE__{id: Ecto.UUID.t(), dek_version: integer()}

  @spec fresh(Ecto.UUID.t()) :: t()
  def fresh(id), do: %__MODULE__{id: id, dek_version: Crypto.row_version_aad_bound()}

  @doc "`%{id => format}` for `rows` (with `id` and `dek_version`) of `schema`."
  @spec lock(module(), [map()]) :: %{Ecto.UUID.t() => t()}
  def lock(schema, rows) do
    now =
      case for(r <- rows, not Crypto.aad_bound?(r.dek_version), do: r.id) do
        [] ->
          %{}

        ids ->
          from(s in schema,
            where: s.id in ^ids,
            order_by: s.id,
            lock: "FOR NO KEY UPDATE",
            select: {s.id, s.dek_version}
          )
          |> Repo.all()
          |> Map.new()
      end

    # A row gone since keeps what was read: the write matches nothing.
    Map.new(rows, fn r ->
      {r.id, %__MODULE__{id: r.id, dek_version: Map.get(now, r.id, r.dek_version)}}
    end)
  end

  @spec lock_one(module(), %{:id => Ecto.UUID.t(), optional(atom()) => term()}) :: t()
  def lock_one(schema, %{id: id} = row), do: Map.fetch!(lock(schema, [row]), id)

  @spec aad(t(), atom(), atom()) :: binary()
  def aad(%__MODULE__{id: id, dek_version: version}, table, column),
    do: Crypto.row_aad(table, column, id, version)
end
