defmodule Engram.Attachments.SegmentGoldenTest do
  use ExUnit.Case, async: true

  alias Engram.Attachments.SegmentedCipher
  alias Engram.Native

  # Format v2's golden vectors (native/engram_core/fixtures/segment_v2.json),
  # sealed by SegmentedCipher before its framing moved to engram_core. The
  # Rust tests assert the same file; the wasm clients will too.
  @f "native/engram_core/fixtures/segment_v2.json"
     |> File.read!()
     |> Jason.decode!(keys: :atoms)

  defp unhex(h), do: Base.decode16!(h, case: :lower)

  # Byte i is i mod 251 (segment.rs builds the same): one 251-byte cycle
  # copied whole, never byte by byte (see the heap test below).
  @cycle for i <- 0..250, into: <<>>, do: <<i>>
  defp pattern(size), do: binary_part(:binary.copy(@cycle, div(size, 251) + 1), 0, size)

  test "constants" do
    assert SegmentedCipher.overhead() == @f.overhead
    assert SegmentedCipher.max_size() == @f.max_parts * @f.part_size
  end

  for %{name: name} = s <- @f.segments do
    @s s
    test "segment #{name}: opens, and seals to the same bytes" do
      %{key: key, upload_id: up, index: i, count: n, plain: plain, sealed: sealed} = @s
      {key, plain, sealed} = {unhex(key), unhex(plain), unhex(sealed)}

      assert SegmentedCipher.open_segment(sealed, key, up, i, n) == {:ok, plain}
      assert :error = SegmentedCipher.open_segment(sealed, key, up, i, n + 1)

      <<nonce::binary-12, _::binary>> = sealed
      {:ok, raw} = Ecto.UUID.dump(up)
      assert Native.segment_seal_with_nonce_nif(plain, key, raw, i, n, nonce) == sealed

      # A fresh seal under a random nonce opens to the same plaintext.
      fresh = SegmentedCipher.seal_segment(plain, key, up, i, n)
      refute fresh == sealed
      assert SegmentedCipher.open_segment(fresh, key, up, i, n) == {:ok, plain}
    end
  end

  # Opens an object segment by segment at the offsets SegmentedCipher gives,
  # the way Attachments.read_segment/3 does, and checks its exact length.
  defp read_object(%{key: key, upload_id: up, size: size, part_size: ps, object: object}) do
    {key, object} = {unhex(key), unhex(object)}
    count = max(div(size + ps - 1, ps), 1)
    ranges = for i <- 0..(count - 1), do: SegmentedCipher.segment_range(size, ps, i)
    {last_off, last_len, _} = List.last(ranges)

    if byte_size(object) != last_off + last_len do
      :error
    else
      Enum.reduce_while(Enum.with_index(ranges), {:ok, ""}, fn {{off, len, _}, i}, {:ok, acc} ->
        case SegmentedCipher.open_segment(binary_part(object, off, len), key, up, i, count) do
          {:ok, p} -> {:cont, {:ok, acc <> p}}
          :error -> {:halt, :error}
        end
      end)
    end
  end

  for %{name: name, ok: true} = o <- @f.objects do
    @o o
    test "object #{name} opens" do
      assert read_object(@o) == {:ok, unhex(@o.plain)}
      assert unhex(@o.plain) == pattern(@o.size)
    end
  end

  for %{name: name, ok: false} = o <- @f.objects do
    @o o
    test "object #{name} fails" do
      assert read_object(@o) == :error
    end
  end

  test "layouts follow the part-size rule" do
    for l <- @f.layouts do
      if l[:error] == "too_large" do
        assert SegmentedCipher.layout(l.size) == :error
      else
        assert SegmentedCipher.layout(l.size) == {:ok, l.part_size, l.count}
        {off, len, plain} = SegmentedCipher.segment_range(l.size, l.part_size, l.count - 1)
        assert plain == l.last_plain
        assert off + len == l.sealed_size
        assert SegmentedCipher.segment_range(l.size, l.part_size, l.count) == nil
      end
    end
  end

  test "plaintext digests match, fed in any split" do
    for %{size: size, digest: want} <- @f.digests do
      plain = pattern(size)
      assert SegmentedCipher.plaintext_digest([plain]) == unhex(want), "#{size}"

      pieces = for <<piece::binary-size(3_000_017) <- plain>>, do: piece
      rest = binary_part(plain, length(pieces) * 3_000_017, rem(size, 3_000_017))
      assert SegmentedCipher.plaintext_digest(pieces ++ [rest]) == unhex(want), "#{size}"
    end
  end

  # A byte-at-a-time build of the 16 MiB digest input held 896 MB of heap
  # in one test process and spiked its CI partition (MEMWATCH, #2938).
  test "the 16 MiB pattern builds in under 64 MB of process heap" do
    {_pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{
          size: div(64 * 1_048_576, 8),
          kill: true,
          error_logger: false
        })

        exit({:size, byte_size(pattern(16_777_221))})
      end)

    assert_receive {:DOWN, ^ref, :process, _, {:size, 16_777_221}}, 30_000
  end

  test "the pattern is i mod 251, across cycle edges" do
    for size <- [0, 1, 250, 251, 252, 503, 1_000] do
      assert pattern(size) == for(i <- 0..(size - 1)//1, into: <<>>, do: <<rem(i, 251)>>)
    end
  end

  test "an empty file's digest is SHA-256 of a zero chunk count" do
    assert SegmentedCipher.plaintext_digest([]) == :crypto.hash(:sha256, <<0::32>>)
  end
end
