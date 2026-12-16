defmodule Engram.Attachments.SegmentedCipher do
  @moduledoc """
  Attachment content format v2: a random per-file key seals the content as
  independent segments (one per upload part), and the user's DEK wraps only
  that key. Uploads can resume part by part, downloads can stream, and DEK
  rotation rewraps 32 bytes instead of re-encrypting the object.

  The format itself (framing, segment AAD, layout, reader rules and the v2
  plaintext digest) is defined once, in `native/engram_core/src/segment.rs`,
  which clients also run as wasm32; this module reaches it through the NIF.
  Golden vectors: `native/engram_core/fixtures/segment_v2.json`.

  A sealed segment is `nonce(12) || ciphertext || tag(16)`, exactly
  `overhead/0` bytes larger than its plaintext (never compressed).

  Segment AAD: `"attachments\\0segment\\0" <> upload_id(16 raw bytes) <>
  <<index::32, count::32, final::8>>`, `final` = `index == count - 1`.
  Binding all four rejects reordered segments, segments swapped in from
  another upload, and a stream truncated at a non-final segment.

  The wrapped file key's AAD is `Crypto.aad_for_row(:attachments, :file_key, att_id)`.
  """

  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Native

  @spec new_file_key() :: <<_::256>>
  def new_file_key, do: :crypto.strong_rand_bytes(32)

  @doc "Bytes a sealed segment adds to its plaintext."
  @spec overhead() :: pos_integer()
  def overhead, do: elem(Native.segment_limits(), 0)

  @doc "The largest file the part-size rule accepts."
  @spec max_size() :: pos_integer()
  def max_size, do: elem(Native.segment_limits(), 2)

  @doc "The part size new uploads use (the part-size rule's answer today)."
  @spec part_size() :: pos_integer()
  def part_size, do: elem(Native.segment_limits(), 1)

  @doc """
  The part-size rule: `{:ok, part_size, part_count}` for a new upload of
  `size` bytes, or `:error` past `max_size/0`. A 0-byte file is one empty
  segment.
  """
  @spec layout(non_neg_integer()) :: {:ok, pos_integer(), pos_integer()} | :error
  def layout(size) do
    case Native.segment_layout(size) do
      {part_size, count} -> {:ok, part_size, count}
      nil -> :error
    end
  end

  @doc """
  Segment `index` (0-based) of a stored `size`-byte file written at
  `part_size`: `{sealed_offset, sealed_len, plain_len}`, or nil past the
  last segment.
  """
  @spec segment_range(non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {non_neg_integer(), pos_integer(), non_neg_integer()} | nil
  def segment_range(size, part_size, index), do: Native.segment_range(size, part_size, index)

  @doc """
  The segments a plaintext byte range `first..last` (inclusive, an HTTP
  Range) of a stored file touches: `[{index, lo, hi}]`, bytes `lo..hi` of
  each segment's plaintext, or nil unless `first <= last < size`.
  """
  @spec slices(non_neg_integer(), pos_integer(), non_neg_integer(), non_neg_integer()) ::
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}] | nil
  def slices(size, part_size, first, last),
    do: Native.segment_slices(size, part_size, first, last)

  @doc """
  The v2 plaintext digest (32 raw bytes) of a file given as its bytes in
  order, in pieces of any size: `SHA-256(u32 chunk_count || SHA-256(chunk_1)
  || ...)` over fixed 8 MiB chunks, independent of the part size.
  """
  @spec plaintext_digest(Enumerable.t()) :: <<_::256>>
  def plaintext_digest(pieces), do: Native.segment_digest(pieces)

  @doc """
  `plaintext_digest/1` piece by piece, for a reader that can fail between
  pieces: `digest_new/0`, `digest_update/2` per piece in order,
  `digest_final/1`.
  """
  @spec digest_new() :: reference()
  def digest_new, do: Native.segment_digest_new()

  @spec digest_update(reference(), binary()) :: :ok
  def digest_update(state, piece), do: Native.segment_digest_update(state, piece)

  @spec digest_final(reference()) :: <<_::256>>
  def digest_final(state), do: Native.segment_digest_finish(state)

  @doc """
  `plaintext` sealed whole under `file_key` for `upload_id`, segmented by
  the part-size rule (`layout/1`): `{:ok, part_size, count, sealed}`, the
  object a single PUT stores. A 0-byte file is one 28-byte segment. The
  server route's write (`Engram.Attachments.upsert_attachment/3`), so its
  rows are the same format v2 a chunked or client-sealed upload writes.
  """
  @spec seal_object(binary(), <<_::256>>, Ecto.UUID.t()) ::
          {:ok, pos_integer(), pos_integer(), binary()} | :error
  def seal_object(plaintext, <<_::256>> = file_key, upload_id) when is_binary(plaintext) do
    size = byte_size(plaintext)

    with {:ok, part_size, count} <- layout(size) do
      sealed =
        for i <- 0..(count - 1) do
          {_offset, _len, plain_len} = segment_range(size, part_size, i)

          plaintext
          |> binary_part(i * part_size, plain_len)
          |> seal_segment(file_key, upload_id, i, count)
        end

      {:ok, part_size, count, IO.iodata_to_binary(sealed)}
    end
  end

  @spec wrap_key(<<_::256>>, <<_::256>>, Ecto.UUID.t()) :: {binary(), binary()}
  def wrap_key(<<_::256>> = file_key, dek, att_id),
    do: Envelope.encrypt(file_key, dek, key_aad(att_id))

  @spec unwrap_key(binary(), binary(), <<_::256>>, Ecto.UUID.t()) :: {:ok, <<_::256>>} | :error
  def unwrap_key(wrapped, nonce, dek, att_id) do
    case Envelope.decrypt(wrapped, nonce, dek, key_aad(att_id)) do
      {:ok, <<_::256>> = file_key} -> {:ok, file_key}
      _ -> :error
    end
  end

  @spec seal_segment(binary(), <<_::256>>, Ecto.UUID.t(), non_neg_integer(), pos_integer()) ::
          binary()
  def seal_segment(plaintext, <<_::256>> = file_key, upload_id, index, count)
      when is_integer(index) and is_integer(count) and index >= 0 and index < count do
    case Native.segment_seal(plaintext, file_key, upload_id_bytes(upload_id), index, count) do
      :error -> raise ArgumentError, "segment seal failed: the RNG failed"
      sealed -> sealed
    end
  end

  @spec open_segment(binary(), <<_::256>>, Ecto.UUID.t(), non_neg_integer(), pos_integer()) ::
          {:ok, binary()} | :error
  def open_segment(sealed, <<_::256>> = file_key, upload_id, index, count)
      when is_binary(sealed) and is_integer(index) and is_integer(count) and index >= 0 and
             index < count and count <= 0xFFFFFFFF,
      do: Native.segment_open(sealed, file_key, upload_id_bytes(upload_id), index, count)

  def open_segment(_sealed, _file_key, _upload_id, _index, _count), do: :error

  defp key_aad(att_id), do: Crypto.aad_for_row(:attachments, :file_key, att_id)

  @doc """
  The raw 16 bytes of `upload_id` that segment and segment-index AADs bind
  (formats 2 and 3). The one conversion every attachment NIF caller shares.
  """
  @spec upload_id_bytes(Ecto.UUID.t()) :: <<_::128>>
  def upload_id_bytes(upload_id), do: Ecto.UUID.dump!(upload_id)
end
