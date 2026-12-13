defmodule Engram.Native.GzipTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Engram.Native

  property "gzip round-trips any bytes through OTP's gunzip" do
    check all(bytes <- binary(max_length: 4_096), reps <- integer(1..40)) do
      input = String.duplicate(bytes, reps)
      assert input |> Native.gzip() |> :zlib.gunzip() == input
    end
  end

  test "takes iodata and shrinks JSON text" do
    iodata = List.duplicate([~s({"path":"a/b.md",), ~s("title":"b"},)], 5_000)
    out = Native.gzip(iodata)
    assert :zlib.gunzip(out) == IO.iodata_to_binary(iodata)
    assert byte_size(out) < div(IO.iodata_length(iodata), 5)
  end

  # Prod has one dirty CPU scheduler. A 4-16 KiB reply gzips in about 0.2 ms
  # and must not queue there behind a 2 MiB gzip or a long chunk.
  test "runs inline up to 16 KiB and dirty above, reporting its input" do
    ref = Engram.NativeScheduled.attach_nif_events()
    small = String.duplicate("a", 16_384)
    large = String.duplicate("a", 16_385)

    assert small |> Native.gzip() |> :zlib.gunzip() == small
    assert large |> Native.gzip() |> :zlib.gunzip() == large

    assert_receive {[:engram, :nif, :call, :stop], ^ref, %{input_bytes: 16_384},
                    %{nif: :gzip, dirty: false}}

    assert_receive {[:engram, :nif, :call, :stop], ^ref, %{input_bytes: 16_385},
                    %{nif: :gzip, dirty: true}}
  end

  test "native peak is bounded and nothing leaks" do
    input = :crypto.strong_rand_bytes(2_000_000)
    ref = Engram.NativeScheduled.attach_nif_events()
    Native.gzip(input)

    assert_receive {[:engram, :nif, :call, :stop], ^ref, %{native_peak_bytes: peak},
                    %{nif: :gzip}}

    assert peak <= 3 * byte_size(input) + 1_000_000

    Engram.NativeLeak.assert_no_leak(fn -> Native.gzip("some text to compress") end)
  end
end
