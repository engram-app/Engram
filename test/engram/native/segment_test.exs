defmodule Engram.Native.SegmentTest do
  use ExUnit.Case, async: false

  alias Engram.Native

  # Golden parity lives in test/engram/attachments/segment_golden_test.exs.
  # This is the NIF standard's peak and leak check for the segment NIFs.

  @key :binary.copy(<<7>>, 32)
  @up :binary.copy(<<1>>, 16)

  test "native peak is bounded for a full 8 MiB segment and nothing leaks" do
    input = :crypto.strong_rand_bytes(8_388_608)
    ref = Engram.NativeScheduled.attach_nif_events()

    sealed = Native.segment_seal(input, @key, @up, 0, 1)
    assert {:ok, ^input} = Native.segment_open(sealed, @key, @up, 0, 1)
    assert <<_::256>> = Native.segment_digest([input])

    for nif <- [:segment_seal, :segment_open, :segment_digest_update] do
      assert_receive {[:engram, :nif, :call, :stop], ^ref, %{native_peak_bytes: peak},
                      %{nif: ^nif, dirty: true}}

      assert peak <= byte_size(input) + 1_000_000, "#{nif}: #{peak}"
    end

    Engram.NativeLeak.assert_no_leak(fn ->
      sealed = Native.segment_seal("some bytes", @key, @up, 1, 3)
      {:ok, _} = Native.segment_open(sealed, @key, @up, 1, 3)
      :error = Native.segment_open(sealed, @key, @up, 2, 3)
      Native.segment_digest(["some ", "bytes"])
    end)
  end

  test "bad arguments are :error or nil, never a crash" do
    assert :error = Native.segment_seal("x", <<1, 2>>, @up, 0, 1)
    assert :error = Native.segment_seal("x", @key, @up, 1, 1)
    assert :error = Native.segment_open("short", @key, @up, 0, 1)
    assert :error = Native.segment_open(:binary.copy(<<0>>, 40), @key, @up, 0, 1)
    assert_raise ArgumentError, fn -> Native.segment_open("x", @key, "not16", 0, 1) end
    assert Native.segment_layout(10_000 * 8_388_608 + 1) == nil
    assert Native.segment_range(40, 16, 3) == nil
    assert Native.segment_slices(40, 16, 0, 40) == nil
    assert Native.segment_slices(40, 16, 6, 5) == nil
  end

  test "slices map a plaintext byte range onto segments" do
    assert Native.segment_slices(40, 16, 0, 39) == [{0, 0, 15}, {1, 0, 15}, {2, 0, 7}]
    assert Native.segment_slices(40, 16, 15, 16) == [{0, 15, 15}, {1, 0, 0}]
    assert Native.segment_slices(40, 16, 39, 39) == [{2, 7, 7}]
  end
end
