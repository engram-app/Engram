# Writes segment_v2.json, the golden vectors for attachment format v2
# (native/engram_core/src/segment.rs). Asserted by the engram_core tests and
# test/engram/attachments/segment_golden_test.exs; the wasm clients will
# assert the same file.
#
# The sealed segments were produced by `SegmentedCipher.seal_segment/5` as it
# was BEFORE its framing moved to engram_core (main at 3b1ae36f6), so the
# Rust code is pinned to what existing rows hold. Nonces are random: a re-run
# writes different (equally valid) bytes. Re-run only to add cases:
#
#   MIX_ENV=test mix run --no-start native/engram_core/fixtures/segment_v2.gen.exs
#
# Layout rows for size > 0 follow `Uploads.start/3`'s
# `div(size + part_size - 1, part_size)` and `part_bytes/2`; size 0 (no
# writer today) is defined as one empty final segment. Digest rows follow
# spec section 4 as amended (review M1): SHA-256(u32 chunk_count ||
# SHA-256(chunk_1) || ...) over fixed 8 MiB chunks, independent of part size.

alias Engram.Attachments.SegmentedCipher
alias Engram.Attachments.Uploads
alias Engram.Crypto
alias Engram.Crypto.Envelope

hex = &Base.encode16(&1, case: :lower)
key = fn n -> :crypto.hash(:sha256, "segment_v2 key #{n}") end
up_a = "0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0"
up_b = "00000000-0000-4000-8000-000000000001"

# What SegmentedCipher.segment_aad/3 (private) builds. Checked below: every
# sealed vector must open under exactly these bytes, so a wrong guess here
# cannot reach the file.
aad = fn up, i, n ->
  {:ok, raw} = Ecto.UUID.dump(up)
  final = if i == n - 1, do: 1, else: 0
  Crypto.aad_prefix(:attachments, :segment) <> raw <> <<i::32, n::32, final::8>>
end

seal = fn plain, k, up, i, n ->
  sealed = SegmentedCipher.seal_segment(plain, k, up, i, n)
  <<nonce::binary-12, ct::binary>> = sealed
  {:ok, ^plain} = Envelope.decrypt(ct, nonce, k, aad.(up, i, n))
  {:ok, ^plain} = SegmentedCipher.open_segment(sealed, k, up, i, n)
  sealed
end

segment = fn name, plain, k, up, i, n ->
  %{
    name: name,
    key: hex.(k),
    upload_id: up,
    index: i,
    count: n,
    plain: hex.(plain),
    aad: hex.(aad.(up, i, n)),
    sealed: hex.(seal.(plain, k, up, i, n))
  }
end

segments = [
  segment.("single", "hello", key.(1), up_a, 0, 1),
  segment.("empty_final", "", key.(1), up_a, 0, 1),
  segment.("first_of_three", "part one", key.(2), up_b, 0, 3),
  segment.("middle_of_three", "part two", key.(2), up_b, 1, 3),
  segment.("final_of_three", "end", key.(2), up_b, 2, 3),
  segment.("high_index", :binary.copy("z", 100), key.(3), up_a, 9_998, 10_000),
  segment.("max_index_final", "last", key.(3), up_a, 9_999, 10_000)
]

# Whole objects at a small test part size, so the reader rules can be tested
# without 8 MiB vectors.
plain_of = fn size -> for(i <- 0..(size - 1)//1, into: <<>>, do: <<rem(i, 251)>>) end

object = fn name, size, ps, k, up ->
  plain = plain_of.(size)
  n = max(div(size + ps - 1, ps), 1)

  segs =
    for i <- 0..(n - 1) do
      len = if i == n - 1, do: size - (n - 1) * ps, else: ps
      seal.(binary_part(plain, i * ps, len), k, up, i, n)
    end

  {%{name: name, key: hex.(k), upload_id: up, size: size, part_size: ps, plain: hex.(plain)},
   segs}
end

good = [
  object.("single", 5, 16, key.(4), up_a),
  object.("full_final", 32, 16, key.(4), up_a),
  object.("short_final", 40, 16, key.(5), up_b),
  object.("empty", 0, 16, key.(5), up_b)
]

objects =
  Enum.map(good, fn {o, segs} -> Map.merge(o, %{object: hex.(Enum.join(segs)), ok: true}) end)

{short, [s0, s1, s2]} = Enum.find(good, fn {o, _} -> o.name == "short_final" end)

bad = fn name, segs ->
  Map.merge(short, %{name: name, object: hex.(Enum.join(segs)), ok: false})
end

objects =
  objects ++
    [
      bad.("swapped", [s1, s0, s2]),
      bad.("duplicated", [s0, s0, s2]),
      bad.("final_moved_first", [s2, s0, s1]),
      bad.("truncated_no_final", [s0, s1]),
      bad.("truncated_mid_segment", [s0, s1, binary_part(s2, 0, byte_size(s2) - 1)]),
      bad.("trailing_byte", [s0, s1, s2, <<0>>]),
      bad.("trailing_segment", [s0, s1, s2, s2])
    ]

ps = Uploads.part_size()
max_parts = 10_000

layout = fn size ->
  if size > max_parts * ps do
    %{size: size, error: "too_large"}
  else
    n = max(div(size + ps - 1, ps), 1)
    last = size - (n - 1) * ps

    %{
      size: size,
      part_size: ps,
      count: n,
      last_plain: last,
      sealed_size: size + n * SegmentedCipher.overhead()
    }
  end
end

layouts =
  Enum.map([0, 1, ps - 1, ps, ps + 1, 3 * ps + 7, max_parts * ps, max_parts * ps + 1], layout)

chunk = 8_388_608

digest = fn size ->
  plain = plain_of.(size)
  n = div(size + chunk - 1, chunk)

  hashes =
    for i <- 0..(n - 1)//1,
        do: :crypto.hash(:sha256, binary_part(plain, i * chunk, min(chunk, size - i * chunk)))

  %{size: size, chunk_count: n, digest: hex.(:crypto.hash(:sha256, [<<n::32>> | hashes]))}
end

digests = Enum.map([0, 1, 3, chunk - 1, chunk, chunk + 1, 2 * chunk + 5], digest)

out = %{
  "_comment" =>
    "Golden vectors for attachment format v2; generated by segment_v2.gen.exs. Hex bytes. Object and digest plaintext byte i is i mod 251.",
  "aad_prefix" => hex.(Crypto.aad_prefix(:attachments, :segment)),
  "overhead" => SegmentedCipher.overhead(),
  "part_size" => ps,
  "max_parts" => max_parts,
  "hash_chunk" => chunk,
  "segments" => segments,
  "objects" => objects,
  "layouts" => layouts,
  "digests" => digests
}

File.write!(Path.join(__DIR__, "segment_v2.json"), Jason.encode_to_iodata!(out, pretty: true))
IO.puts("wrote segment_v2.json")
