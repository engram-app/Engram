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

  test "always runs on a dirty scheduler and reports its input" do
    ref = Engram.NativeScheduled.attach_nif_events()
    Native.gzip("x")

    assert_receive {[:engram, :nif, :call, :stop], ^ref, %{input_bytes: 1},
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
