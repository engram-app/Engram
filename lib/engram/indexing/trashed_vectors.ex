defmodule Engram.Indexing.TrashedVectors do
  @moduledoc """
  How long a trashed note keeps its vectors and chunk rows: the one home of
  the `trashed_vectors_keep_hours` flag (default 0: they go at once, with the
  note's own `Engram.Workers.DeleteNoteIndex`).

  With a wait set, a restore inside it finds every chunk's point and reuse
  fingerprint in place, so it embeds nothing and charges nothing. The note
  still leaves every list and search at once, its keyword docs included
  (`Indexing.unlist_trashed_note/1`); only the removal of its vectors and
  chunk rows waits, for `Engram.Workers.PurgeTrashedVectors`. "Delete
  forever", "empty trash", the trash purge and vault and account deletes never
  ask here: they remove everything when they run.

  Runbook: `docs/context/trashed-vectors-wait.md`.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Engram.Notes.HardDelete
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags

  # How far past its wait a note's removal can be on a healthy system (the
  # purge runs at most once an hour per owner, then queues). Before that the
  # note is the purge's, not a stranded one.
  @late_s 3 * 3600

  @doc "The wait in hours; 0 is off."
  @spec keep_hours() :: non_neg_integer()
  def keep_hours, do: ServiceConfig.get(:trashed_vectors_keep_hours, 0)

  @doc """
  Whether `keep_hours/0` is the real value: a job can run before this node
  has read its flags, and the default would remove what the flag keeps.
  """
  @spec settled?() :: boolean()
  def settled?, do: Flags.settled?()

  @doc "Notes trashed at or before this moment have waited long enough."
  @spec cutoff(DateTime.t()) :: DateTime.t()
  def cutoff(now \\ DateTime.utc_now()), do: DateTime.add(now, -keep_hours(), :hour)

  @doc "Whether a note trashed at `deleted_at` still keeps its vectors."
  @spec keep?(DateTime.t()) :: boolean()
  def keep?(deleted_at),
    do: keep_hours() > 0 and DateTime.compare(deleted_at, cutoff()) == :gt

  @doc "Whether the purge should have removed them by now (`OrphanSweep`'s question)."
  @spec overdue?(DateTime.t()) :: boolean()
  def overdue?(deleted_at),
    do: keep_hours() == 0 or DateTime.compare(deleted_at, oldest_kept()) == :lt

  @doc """
  At most `limit` ids of `user_id`'s trashed notes that can still hold points,
  newest first, in the vaults `vault_ids` (nil: every vault). Search leaves
  them out. One bounded range: of `notes_trashed_vault_page` for one vault, of
  `notes_trashed_user_deleted_at` for all. Several vaults filter the latter and
  can read past the owner's trash in the others. No query while the wait is off.
  """
  @spec note_ids(Ecto.UUID.t(), [Ecto.UUID.t()] | nil, pos_integer()) :: [Ecto.UUID.t()]
  def note_ids(user_id, vault_ids, limit) do
    if keep_hours() == 0 do
      []
    else
      query =
        from(n in HardDelete.user_trashed(),
          where: n.user_id == ^user_id and n.deleted_at > ^oldest_kept(),
          order_by: [desc: n.deleted_at],
          limit: ^limit,
          select: n.id
        )

      # Unnamed: a generic plan can walk another trash index past other vaults'
      # rows (docs/context/notes-generic-plan-mis-pick.md).
      Repo.with_tenant!(user_id, fn ->
        query |> in_vaults(vault_ids) |> Repo.all(prepare: :unnamed)
      end)
    end
  end

  defp in_vaults(query, nil), do: query
  defp in_vaults(query, [id]), do: where(query, [n], n.vault_id == ^id)
  defp in_vaults(query, ids), do: where(query, [n], n.vault_id in ^ids)

  defp oldest_kept, do: DateTime.add(cutoff(), -@late_s)
end
