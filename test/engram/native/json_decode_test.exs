defmodule Engram.Native.JsonDecodeTest do
  # async: false — the leak test reads a process-wide counter.
  use ExUnit.Case, async: false

  alias Engram.Native

  @docs [
    ~s({}),
    ~s([]),
    ~s({"a":1,"a":2.5,"b":{"c":true,"c":false}}),
    ~s({"n":[0,-0,1,-1,1.0,-0.0,1e5,1E-7,2.5e+3,18446744073709551615,-9223372036854775808]}),
    ~s({"s":"\\u00e9\\ud83d\\ude42 \\"q\\" \\\\ \\n\\t","u":"東京","e":""}),
    ~s({"t":true,"f":false,"z":null,"deep":{"a":[{"b":[[]]}]}}),
    ~s(  [1, 2 ,3 ]  ),
    ~s("bare string"),
    ~s(42),
    ~s(0.30000000000000004)
  ]

  test "returns exactly what Jason.decode/1 returns" do
    for doc <- @docs do
      assert Native.json_decode(doc) == Jason.decode(doc), doc
    end
  end

  # The shape it exists for: a Qdrant query response with dense vectors.
  test "a search response with vectors decodes identically, floats bit for bit" do
    :rand.seed(:exsss, {3, 1, 4})

    points =
      for i <- 1..60 do
        %{
          "id" => "00000000-0000-0000-0000-#{String.pad_leading("#{i}", 12, "0")}",
          "score" => :rand.uniform(),
          "payload" => %{"text" => "chunk #{i} ✓", "aad_version" => 2},
          "vector" => %{"dense" => for(_ <- 1..1024, do: :rand.uniform() - 0.5)}
        }
      end

    body = Jason.encode!(%{"result" => %{"points" => points}, "status" => "ok", "time" => 0.01})
    assert byte_size(body) > 16_384, "fixture must exercise the dirty path"
    assert Native.json_decode(body) == Jason.decode(body)
  end

  # Documented difference: serde reports "-0" as the float -0.0, Jason as the
  # integer 0. Qdrant never emits it; pinned so a change is deliberate.
  test "-0 decodes as -0.0" do
    assert Native.json_decode("-0") == {:ok, -0.0}
  end

  test "malformed text is an error, never a partial decode" do
    for bad <- ["{", "", "[1,]", "nul", ~s({"a":1}x)] do
      assert Native.json_decode(bad) == {:error, :invalid_json}, bad
    end
  end

  # Documented limit: serde_json stops at 128 levels where Jason has none.
  # Qdrant responses nest a handful deep.
  test "nesting past 128 levels is refused" do
    assert {:ok, _} = Native.json_decode(String.duplicate("[", 120) <> String.duplicate("]", 120))
    deep = String.duplicate("[", 200) <> String.duplicate("]", 200)
    assert Native.json_decode(deep) == {:error, :invalid_json}
  end

  # A stack overflow in a NIF kills the whole node, so the depth limit must
  # hold for any input, not just plain nesting.
  test "100k open brackets are refused, not a crash" do
    assert Native.json_decode(String.duplicate("[", 100_000)) == {:error, :invalid_json}
  end

  test "a repeated key keeps the first value, however many keys there are" do
    pairs = Enum.map_join(1..5_000, ",", &~s("k#{&1}":#{&1}))
    doc = "{" <> pairs <> "," <> String.replace(pairs, ":", ":9") <> "}"
    assert Native.json_decode(doc) == Jason.decode(doc)
  end

  # Comparing each key with every earlier one is quadratic, inside a call that
  # nothing can stop.
  test "a huge object decodes in linear time" do
    doc = "{" <> Enum.map_join(1..300_000, ",", &~s("k#{&1}":1)) <> "}"
    {us, {:ok, map}} = :timer.tc(fn -> Native.json_decode(doc) end)
    assert map_size(map) == 300_000
    assert us < 10_000_000
  end

  test "max_values counts values and keys, and is not an invalid_json" do
    assert Native.json_decode(~s({"a":[1,2]}), 5) == {:ok, %{"a" => [1, 2]}}
    assert Native.json_decode(~s({"a":[1,2]}), 4) == {:error, :too_many_values}
    assert Native.json_decode("[1,", 5) == {:error, :invalid_json}
  end

  # RUSTSEC-2026-0650: serde_json's own `Value` re-parsed the string under a
  # "$serde_json::private::RawValue" key with a fresh depth counter. This
  # decoder has its own visitor, so that key is ordinary data, as in Jason.
  test "the RUSTSEC-2026-0650 payload is plain data, decoded as Jason does" do
    payload =
      Enum.reduce(1..50, "1", fn _, nested ->
        text =
          (String.duplicate("[", 120) <> nested <> String.duplicate("]", 120))
          |> String.replace("\\", "\\u005c")
          |> String.replace(~s("), "\\u0022")

        ~s({"$serde_json::private::RawValue":"#{text}"})
      end)

    assert {:ok, %{"$serde_json::private::RawValue" => inner}} = Native.json_decode(payload)
    assert is_binary(inner)
    assert Native.json_decode(payload) == Jason.decode(payload)
  end

  describe "memory standard" do
    # The serde Value tree is the transient: bounded by a multiple of the text.
    test "native peak stays within a small multiple of the input" do
      body =
        Jason.encode!(%{"points" => for(_ <- 1..200, do: for(_ <- 1..1024, do: :rand.uniform()))})

      {_, peak} = Native.json_decode_dirty_nif(body, 1_000_000, false, false)
      assert peak <= 4 * byte_size(body) + 65_536
    end

    test "repeated calls leak nothing" do
      doc = ~s({"a":[1,2.5,"x",{"b":null}]})
      Engram.NativeLeak.assert_no_leak(fn -> Native.json_decode_nif(doc, 100, false, false) end)
    end

    test "every call emits [:engram, :nif, :call, :stop]" do
      ref = Engram.NativeScheduled.attach_nif_events()
      Native.json_decode("[1]")
      assert_received {_, ^ref, %{input_bytes: 3}, %{nif: :json_decode}}
    end
  end

  test "16 KB runs on the calling scheduler, a byte more dirty" do
    Engram.NativeScheduled.assert_scheduled(
      :json_decode,
      &Native.json_decode(~s(") <> String.duplicate("a", &1 - 2) <> ~s("))
    )
  end
end
