defmodule Engram.LegacyPoints do
  @moduledoc """
  Turns a note the writer just indexed (v5 layout) into what a pre-v5 (v3)
  writer left behind, for tests of the readers that still serve that layout
  while `:legacy_filter_fields` is on (self-host collections keep v3 points
  until each note is rewritten).

  A v3 index: random point ids on the chunk rows, no text or checksum, and
  points whose payload is the legacy note payload (`v3_note_payload/1`, what
  the v3 writer built) plus the chunk text, title and
  heading encrypted per point (`Engram.Crypto.encrypt_qdrant_payload/4`).
  """
  import Ecto.Query, only: [from: 2]

  alias Engram.Crypto
  alias Engram.Notes.{ChunkPoint, Note}
  alias Engram.Repo
  alias Engram.Vector.Qdrant

  @doc """
  Re-keys `note`'s index to v3 points. `store` is a fake Qdrant Agent whose
  state holds `points` (`%{id => payload}`) and optionally `vectors`: the
  v5 points are dropped and v3 ones written under the new ids (vectors
  move with their point). Returns `%{old_id => new_id}`.
  """
  @spec rekey!(Note.t(), Engram.Accounts.User.t(), pid()) :: %{String.t() => String.t()}
  def rekey!(%{id: note_id}, user, store) do
    raw = Repo.one!(from(n in Note, where: n.id == ^note_id), skip_tenant_check: true)
    {:ok, plain} = Crypto.maybe_decrypt_note_fields(raw, user)

    chunks =
      Repo.all(from(c in ChunkPoint, where: c.note_id == ^note_id), skip_tenant_check: true)

    remap = Map.new(chunks, &{&1.point_id, Ecto.UUID.generate()})

    # A v3 row names a random point id and holds no text or checksum (the
    # text lives in the point's payload).
    {:ok, _} =
      Repo.with_tenant(raw.user_id, fn ->
        for {old, new} <- remap do
          Repo.update_all(
            from(c in ChunkPoint, where: c.note_id == ^note_id and c.point_id == ^old),
            set: [point_id: new, slice_sum: nil, display_ct: nil, member_fps: nil]
          )
        end
      end)

    legacy =
      Map.new(chunks, fn chunk ->
        id = Map.fetch!(remap, chunk.point_id)
        {id, legacy_payload(raw, plain, chunk, user, id)}
      end)

    Agent.update(store, fn s ->
      s
      |> Map.update!(:points, &(&1 |> Map.drop(Map.keys(remap)) |> Map.merge(legacy)))
      |> remap_vectors(remap)
    end)

    remap
  end

  defp legacy_payload(raw, plain, chunk, user, id) do
    # A frontmatter chunk has `char_end` 0: its slice is empty.
    from = chunk.char_start || 0
    text = String.slice(plain.content || "", from, max((chunk.char_end || 0) - from, 0))

    base =
      raw
      |> v3_note_payload()
      |> Map.merge(%{title: plain.title, heading_path: nil, text: text})

    {:ok, payload} = Crypto.encrypt_qdrant_payload(base, user, Qdrant.collection_name(), id)
    payload |> Jason.encode!() |> Jason.decode!()
  end

  # The v3 writer's note-level payload: filter HMACs (base64) and plaintext
  # dates, no ciphertext.
  defp v3_note_payload(note) do
    %{
      user_id: to_string(note.user_id),
      vault_id: to_string(note.vault_id),
      path_hmac: b64(note.path_hmac),
      folder_hmac: b64(note.folder_hmac),
      tags_hmac: Enum.map(note.tags_hmac || [], &Base.encode64/1),
      type_hmac: b64(note.type_hmac),
      fm_timestamp: note.fm_timestamp && DateTime.to_unix(note.fm_timestamp),
      fm_created: note.fm_created && DateTime.to_unix(note.fm_created)
    }
  end

  defp b64(nil), do: nil
  defp b64(bin), do: Base.encode64(bin)

  defp remap_vectors(%{vectors: vectors} = s, remap),
    do: %{s | vectors: Map.new(vectors, fn {id, v} -> {Map.get(remap, id, id), v} end)}

  defp remap_vectors(s, _remap), do: s
end
