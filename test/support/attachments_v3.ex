defmodule Engram.Test.AttachmentsV3 do
  @moduledoc """
  Builds format-3 attachment rows for tests, with the real sealers
  (`Engram.Native.segment_seal_v3/5`, `segment_index_seal/4`): the server
  never writes v3 in prod, so a test takes a real v2 row (server route) and
  re-seals its object as v3 under the same file key and upload id, as a
  direct v3 commit would leave it.

  Hostile objects: `:segment` replaces segment `i`'s sealed bytes (e.g. a
  bomb from `bomb_segment/5`), `:index_lens` seals an index other than the
  true one (a shifted index).
  """
  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Crypto
  alias Engram.Native
  alias Engram.Repo

  @doc "The file key of row `att` (owned by `user`), unwrapped."
  def file_key!(user, %Attachment{} = att) do
    {:ok, dek} = Crypto.get_dek(Crypto.fresh_user(user))
    {:ok, key} = SegmentedCipher.unwrap_key(att.wrapped_file_key, att.file_key_nonce, dek, att.id)
    key
  end

  def raw_id(upload_id), do: Ecto.UUID.dump!(upload_id)

  @doc """
  Seals a `size`-byte file as v3, segment by segment: `plain_fun.(i,
  plain_len)` gives segment `i`'s plaintext, so a large file is never whole
  in memory. `{sealed_binary, sealed_lens, plaintext_digest}`.
  `opts[:segment]` (`%{i => sealed}`) replaces a segment's sealed bytes.
  """
  def seal_object(key, upload_id, size, plain_fun, opts \\ []) do
    {:ok, part, count} = SegmentedCipher.layout(size)
    raw = raw_id(upload_id)
    digest = SegmentedCipher.digest_new()

    sealed =
      for i <- 0..(count - 1) do
        plain_len = if size == 0, do: 0, else: min(part, size - i * part)
        plain = plain_fun.(i, plain_len)
        :ok = SegmentedCipher.digest_update(digest, plain)

        case Keyword.get(opts, :segment, %{}) do
          %{^i => hostile} ->
            hostile

          _ ->
            sealed = Native.segment_seal_v3(plain, key, raw, i, count)
            true = is_binary(sealed)
            sealed
        end
      end

    {IO.iodata_to_binary(sealed), Enum.map(sealed, &byte_size/1),
     SegmentedCipher.digest_final(digest)}
  end

  @doc """
  Turns the v2 row `att` (whose plaintext is `plaintext`, or given per
  segment by `opts[:plain_fun]` with `opts[:size]`) into a v3 row in place:
  new object version, `encryption_version = 3`, the sealed index and
  sealed size, and the content hash of the plaintext sealed. Returns the
  reloaded row.
  """
  def v3_row!(user, %Attachment{} = att, plaintext, opts \\ []) do
    key = file_key!(user, att)
    size = Keyword.get(opts, :size, plaintext && byte_size(plaintext))

    plain_fun =
      Keyword.get(opts, :plain_fun, fn i, len ->
        {:ok, part, _} = SegmentedCipher.layout(size)
        binary_part(plaintext, i * part, len)
      end)

    {object, lens, digest} = seal_object(key, att.upload_id, size, plain_fun, opts)
    {:ok, content_key} = Crypto.dek_content_hash_key(Crypto.fresh_user(user))
    index_lens = Keyword.get(opts, :index_lens, lens)
    index = Native.segment_index_seal(index_lens, key, raw_id(att.upload_id), size)
    true = is_binary(index)
    {:ok, part, count} = SegmentedCipher.layout(size)

    {:ok, version} =
      Engram.Storage.written_version(Engram.Storage.adapter().put(att.storage_key, object, []))

    set = [
      encryption_version: 3,
      segment_index: index,
      sealed_size: byte_size(object),
      segment_size: part,
      segment_count: count,
      size_bytes: size,
      content_hash: Attachments.content_hash(content_key, digest),
      storage_version_id: version,
      storage_key_fp: Attachments.key_fp(att.storage_key)
    ]

    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: set],
        skip_tenant_check: true
      )

    Repo.get!(Attachment, att.id, skip_tenant_check: true)
  end

  @doc """
  A sealed v3 segment around a hand-built body: a zstd frame that declares
  `plain_len + 1` bytes (one RLE block, so it is tiny and inside the ratio
  cap) behind codec byte 1. Every reader must refuse it (`inflate_exact`).
  Uses CORE's test hook `segment_seal_v3_body_nif/7`.
  """
  def bomb_segment(key, upload_id, index, count, plain_len) do
    declared = plain_len + 1
    # Magic, FHD (4-byte content size, single segment, no checksum), size,
    # one last RLE block of `declared` copies of byte 0x61.
    frame =
      <<0x28, 0xB5, 0x2F, 0xFD, 0xA0, declared::little-32,
        Bitwise.bor(Bitwise.bsl(declared, 3), 0b011)::little-24, 0x61>>

    nonce = :crypto.strong_rand_bytes(12)

    sealed =
      Native.segment_seal_v3_body_nif(
        <<1>> <> frame,
        key,
        raw_id(upload_id),
        index,
        count,
        plain_len,
        nonce
      )

    true = is_binary(sealed)
    sealed
  end

  @doc """
  Compressible text (a few times under zstd, well inside the 32x cap),
  deterministic per `seed`: random words from a small vocabulary.
  """
  def text(len, seed \\ 0) do
    words = ~w(alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi pi)
    words = List.to_tuple(Enum.map(words, &(&1 <> " ")))
    state = :rand.seed_s(:exsss, {seed, 17, 42})

    {chunks, _} =
      Enum.map_reduce(1..div(len, 4 + 1)//1, state, fn _, st ->
        {n, st} = :rand.uniform_s(tuple_size(words), st)
        {elem(words, n - 1), st}
      end)

    bytes = IO.iodata_to_binary(chunks)
    pad = max(len - byte_size(bytes), 0)
    binary_part(bytes <> :binary.copy("z", pad), 0, len)
  end
end
