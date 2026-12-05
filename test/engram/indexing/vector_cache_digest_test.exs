defmodule Engram.Indexing.VectorCacheDigestTest do
  @moduledoc """
  The vector cache key's bytes must never drift: a changed digest is a cache
  miss, and a miss is a paid re-embed. These digests were taken from
  `VectorCache.digest/2` on origin/main `e5e5e3d28`, before `digests/2`
  (normalize once per text, every model) existed.
  """
  use ExUnit.Case, async: true

  alias Engram.Indexing.VectorCache

  @large [model: "voyage-4-large", dims: 1024, dtype: "float", input_type: "document"]
  @lite [model: "voyage-4-lite", dims: 1024, dtype: "float", input_type: "document"]

  # Each covers a branch of `normalize/1`: ASCII, NFD to NFC, every kind of
  # `\p{Cf}` (ZWSP, soft hyphen, BOM, word joiner, the ZWJ inside an emoji),
  # Hangul jamo composition, CJK, invalid UTF-8 (hashed as given), iodata.
  @texts [
    ascii: "Plain prose about gardens.\n\nTomatoes like sun.",
    nfd: "cafe\u{301} pass\u{301}word",
    cf: "pass\u{200B}word soft\u{AD}hyphen \u{FEFF}bom word\u{2060}joiner",
    zwj: "family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} done",
    jamo: "\u{1100}\u{1161}\u{11A8} hangul",
    cjk: "日本語のテキスト、句読点。",
    invalid: <<"bad ", 0xFF, 0xC3, " bytes ", 0xE2, 0x82>>,
    iodata: ["ab", ["c", ?d], "e\u{301}"],
    empty: ""
  ]

  @golden %{
    ascii: [
      "4ffb34ccc3b904cc89c6b167273acfa66cbd5eb236005ecf9a6febe133dba824",
      "615461f3e04c72fa03213f7543eb9adb4103d522575f2e6bb32a94e61012883d"
    ],
    nfd: [
      "4f7e77c9c81211a7534157ef65a340870ade752e9343df86de2f6fa82aabf880",
      "4cea113c01565dba2d767d70185217688cf8803974825011e49371d31924f21a"
    ],
    cf: [
      "0e451c885e20e202a7a48091138c5fa48e79aab957562e1baf689ad804d31cc0",
      "2c2180319965caa4178be6e46209c03b5209c4661cc430a124cdca3303d11595"
    ],
    zwj: [
      "34acce70b430c666338eb69a382893b9a2ac0343567e6135a52ed7dda04f976c",
      "ba81c4f28c12193fbd088102f14b605c95a4fcb17a09618ed3e0f8058091e513"
    ],
    jamo: [
      "b3634aed777cd2f4a382acd1ea7591858be953f6bdf363555e09f753eb292773",
      "2d013ca73b07e33d46b9386f02925fe9042e1e6297acd01a95538aeac1a77860"
    ],
    cjk: [
      "6786190620a5ed42795714ff7e77503493ff1b1787fd596665779a1b82d2e629",
      "35e3a4f7f4608aff161132c3a8d9985d40188194a3793253c6b89825a858855d"
    ],
    invalid: [
      "4c21c6303c4311390070b6f709252d8630a05329edfc086b19af0a63cdffa22c",
      "e719598a49d188d5e5b1c74a45485f43bd1304b1ae95511f3217ec35e9db423f"
    ],
    iodata: [
      "b9c23f23d9beb89a59e2ac8795c863c1cd40dce4f21c5117f8e9a512c1a2f53b",
      "c2d2a010a8a2a945ab3dc5e8071fa56dae4035ef610c72af09c10833c6dca4c0"
    ],
    empty: [
      "8e3e0b323de04e0617be8cad9c1209acafb50c547c1c5ae7c001424afdcf0941",
      "05b5bbd5add44fc853188f9648566926a722c77d5fcffead370cd7de5937a9bc"
    ]
  }

  test "digest/2, digests/2 and digests_many/2 are byte-identical to the pinned digests" do
    hex = fn ds -> Enum.map(ds, &Base.encode16(&1, case: :lower)) end
    {names, texts} = Enum.unzip(@texts)

    assert Map.new(@texts, fn {name, text} ->
             {name, hex.([VectorCache.digest(text, @large), VectorCache.digest(text, @lite)])}
           end) == @golden

    assert Map.new(@texts, fn {name, text} ->
             {name, hex.(VectorCache.digests(text, [@large, @lite]))}
           end) == @golden

    assert names
           |> Enum.zip(VectorCache.digests_many(texts, [@large, @lite]))
           |> Map.new(fn {name, ds} -> {name, hex.(ds)} end) == @golden
  end

  test "digests/2 equals digest/2 under each option set, in order" do
    for {name, text} <- @texts do
      assert VectorCache.digests(text, [@large, @lite]) ==
               [VectorCache.digest(text, @large), VectorCache.digest(text, @lite)],
             "#{name}"

      assert VectorCache.digests(text, []) == []
    end
  end
end
