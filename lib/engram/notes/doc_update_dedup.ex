defmodule Engram.Notes.DocUpdateDedup do
  @moduledoc """
  Drops an exact repeat of a room-free `crdt_doc_update` without opening the
  note's room.

  A phone on a flapping connection re-sends updates whose ack died with the
  socket. Each repeat started (or cold-loaded) the note's room just to apply
  bytes the doc already holds: prod 2026-12-04 saw 522 room-free updates from
  one device in 10 minutes, with the room LRU evicting at 153 resident
  against a cap of 64.

  The plugin sends `update_id`, the lowercase hex SHA-256 of the frame's
  `b64`. After a successful apply this node remembers
  `{vault_id, note_id, update_id} => {head, epoch}`; a later frame with the
  same id is answered from that row. Node-local `Engram.Cache` tables, a
  10 minute TTL and a row cap (a full table stops remembering, it never
  refuses), two ETS lookups per frame.

  ## Why a hit is safe

    * The id is recomputed from `b64` before use, so a hit means these exact
      bytes were applied, and their apply was acknowledged only after the
      room's tail append committed (`CrdtTransport.apply_update/6`). Yjs
      updates are idempotent: applying them again changes nothing.
    * The server never removes an update from a live note's lineage
      (checkpoints fold, the genesis seed folds row + tail). What CAN lose it
      is the note leaving (delete, vault delete, purge) or its room being
      discarded (quarantine, state backfill, the genesis race). Every one of
      those goes through `CrdtRegistry.terminate_room/1` or
      `terminate_rooms/1`, which calls `forget/1`.
    * `forget/1` evicts the note's EPOCH (cluster-wide), not its rows. A row
      only hits while it carries the note's current epoch, and the epoch is
      read BEFORE the apply, so an apply that straddles a forget remembers
      under the dead epoch and never hits.

  The head a hit returns is the one the original apply produced, not the
  note's current head: reading the current head needs the doc (the stored
  `crdt_head` is cleared on every append). The plugin reads only that the
  frame succeeded, and an older head is the safe direction for any reader.
  """

  alias Engram.Cache
  alias Engram.Crypto

  @seen :doc_update_seen
  @epoch :doc_update_epoch
  # Rows per table per node. A row is ~250 bytes, so ~5 MB at the cap; the
  # 2026-12-04 storm was ~50 frames a minute from one device.
  @max_rows 20_000
  @id_bytes 64

  @doc """
  The frame's `update_id` when it is exactly the lowercase hex SHA-256 of
  `b64`, else nil. A malformed or mismatched id is treated as absent, so the
  frame applies as if it carried none.
  """
  @spec update_id(map(), binary()) :: String.t() | nil
  def update_id(%{"update_id" => id}, b64)
      when is_binary(id) and byte_size(id) == @id_bytes and is_binary(b64) do
    if Crypto.sha256_hex(b64) == id, do: id, else: nil
  end

  def update_id(_payload, _b64), do: nil

  @doc "The head a remembered apply of `update_id` returned, or `:miss`."
  @spec lookup(String.t(), String.t(), String.t() | nil) :: {:ok, String.t()} | :miss
  def lookup(_vault_id, _note_id, nil), do: :miss

  def lookup(vault_id, note_id, update_id) do
    with {:ok, {head, epoch}} <- Cache.get(@seen, {vault_id, note_id, update_id}),
         {:ok, ^epoch} <- Cache.get(@epoch, note_id) do
      {:ok, head}
    else
      _ -> :miss
    end
  end

  @doc """
  The note's current epoch, minted if it has none. Read BEFORE the apply and
  passed to `remember/5`. nil (remember nothing) without an id or when the
  table is full.
  """
  @spec epoch(String.t(), String.t() | nil) :: reference() | nil
  def epoch(_note_id, nil), do: nil

  def epoch(note_id, _update_id) do
    case Cache.get(@epoch, note_id) do
      {:ok, epoch} -> epoch
      :miss -> if full?(@epoch), do: nil, else: Cache.fetch(@epoch, note_id, &make_ref/0)
    end
  end

  @doc "Remember a successful apply. A no-op without an id or epoch, or when full."
  @spec remember(String.t(), String.t(), String.t() | nil, reference() | nil, String.t()) :: :ok
  def remember(_vault_id, _note_id, update_id, epoch, _head)
      when is_nil(update_id) or is_nil(epoch),
      do: :ok

  def remember(vault_id, note_id, update_id, epoch, head) do
    if full?(@seen),
      do: :ok,
      else: Cache.put(@seen, {vault_id, note_id, update_id}, {head, epoch})
  end

  @doc """
  Invalidate every remembered update of these notes on every node: their
  state is being discarded or the notes are leaving.
  """
  @spec forget([String.t()]) :: :ok
  def forget(note_ids), do: Cache.evict_many(@epoch, note_ids)

  defp full?(cache), do: Cache.size(cache) >= @max_rows
end
