defmodule Engram.Native.CacheDigestTest do
  @moduledoc """
  The golden set for the vector cache digest in Rust
  (`Engram.Native.cache_digests/2`): every case must equal the Elixir
  digest (`VectorCache.digest/2`, NFC by OTP, `\\p{Cf}` by OTP's PCRE)
  byte for byte. A drifted digest is a cache miss, a miss a paid re-embed.

  The NIF answers nil for text that is not NFC by the quick check, or that
  holds a code point OTP does not assign, and the wrapper computes that text
  in Elixir, so a nil is exact by construction. What must hold: every
  non-nil answer equals Elixir, and ordinary text is rarely nil (else the
  port buys nothing).
  """
  # async: false: the leak test reads a process-wide counter.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Engram.Indexing.VectorCache
  alias Engram.Native
  alias Engram.Parsers.Markdown

  # Every code point through both paths: minutes on a loaded shared box.
  @moduletag timeout: 900_000

  @large [model: "voyage-4-large", dims: 1024, dtype: "float", input_type: "document"]
  @lite [model: "voyage-4-lite", dims: 1024, dtype: "float", input_type: "query"]
  @opts [@large, @lite]
  @prefixes ["v1|voyage-4-large|1024|float|document|", "v1|voyage-4-lite|1024|float|query|"]

  @golden "test/support/fixtures/chunker_golden.json.gz"
  @notes @golden |> File.read!() |> :zlib.gunzip() |> Jason.decode!() |> Enum.map(& &1["input"])

  @max 0x10FFFF

  # Every code point but the surrogates, built at run time. As a module
  # attribute it was a 1.1 M-element literal pasted into each test that read
  # it: compiling this file alone pushed a CI test partition past 4 GB (#2876).
  defp cps, do: Enum.reject(0..@max, &(&1 in 0xD800..0xDFFF))

  defp elixir(text), do: VectorCache.digests(text, @opts)

  # Every text the NIF answered must equal Elixir (all drifts listed, not
  # just the first); returns how many it left to Elixir (nil).
  defp assert_same(texts) do
    {nils, drifts} =
      texts
      |> Enum.chunk_every(4_096)
      |> Enum.reduce({0, []}, fn batch, acc ->
        batch
        |> Native.cache_digests(@prefixes)
        |> Enum.zip(batch)
        |> Enum.reduce(acc, fn
          {nil, _text}, {n, d} -> {n + 1, d}
          {digests, text}, {n, d} -> if digests == elixir(text), do: {n, d}, else: {n, [text | d]}
        end)
      end)

    assert drifts == [],
           "#{length(drifts)} drifts, e.g. " <>
             inspect(drifts |> Enum.reverse() |> Enum.take(20), base: :hex)

    nils
  end

  defp assigned?(cp), do: :unicode_util.lookup(cp).category != {:other, :not_assigned}

  test "the prefix is VectorCache's" do
    assert Native.cache_digests(["x"], @prefixes) == [elixir("x")]
  end

  test "the 809 golden notes and every chunk text they parse to: identical, most in Rust" do
    texts =
      Enum.flat_map(@notes, fn note ->
        chunks = Markdown.parse(note, "Folder/Note.md")
        [note | Enum.flat_map(chunks, &[&1.embed_text, &1.context_text, &1.text])]
      end)

    assert length(texts) > 5_000
    assert assert_same(texts) <= div(length(texts), 20)
  end

  test "every code point alone and around combining marks and format chars" do
    # 8.9 M texts built at once held 3.7-4 GB on CI (#2876): build and check
    # them 4,096 code points at a time instead, same texts, same total.
    {nils, total} =
      0..@max
      |> Stream.reject(&(&1 in 0xD800..0xDFFF))
      |> Stream.chunk_every(4_096)
      |> Enum.reduce({0, 0}, fn cps, {nils, total} ->
        texts = Enum.flat_map(cps, &around/1)
        {nils + assert_same(texts), total + length(texts)}
      end)

    assert total == 8 * (@max + 1 - 2_048)
    # Each code point OTP assigns and the quick check passes is answered in
    # Rust alone (the first variant).
    assert nils < total - 250_000
  end

  defp around(cp) do
    c = <<cp::utf8>>

    [
      c,
      "a" <> c <> "\u{301}",
      c <> c,
      "\u{200B}" <> c <> "\u{AD}",
      c <> "\u{200D}",
      c <> "\u{FE0F}",
      c <> "\u{1F3FB}",
      "\u{E9}" <> c <> "\u{FC}"
    ]
  end

  test "the canonical decomposition of every assigned code point composes back" do
    texts =
      for cp <- cps(),
          assigned?(cp),
          nfd = :unicode.characters_to_nfd_binary(<<cp::utf8>>),
          nfd != <<cp::utf8>>,
          do: "x" <> nfd <> "y"

    assert length(texts) > 2_000
    assert_same(texts)
  end

  test "every precomposed letter next to 64 others, both orders" do
    letters =
      for cp <- cps(),
          match?(
            %{canon: [{0, _}, _ | _], category: {cat, _}} when cat != :mark,
            :unicode_util.lookup(cp)
          ),
          do: <<cp::utf8>>

    # OTP 27 (Unicode 15.0) has 996 of them; later versions only add.
    assert length(letters) > 900
    others = letters |> Enum.take_every(div(length(letters), 64)) |> Enum.take(64)

    assert_same(for a <- letters, b <- others, t <- [a <> b, b <> a, a <> " " <> b], do: t)
  end

  test "Hangul: every syllable from its jamo, and jamo runs" do
    texts =
      for s <- 0xAC00..0xD7A3 do
        jamo = :unicode.characters_to_nfd_binary(<<s::utf8>>)
        [jamo <> jamo <> "\u{1100}\u{1161}", <<s::utf8>>, <<s::utf8, s::utf8>>]
      end

    assert_same(List.flatten(texts))
  end

  test "emoji ZWJ, flags, keycaps and skin tones" do
    texts = [
      "👨\u{200D}👩\u{200D}👧\u{200D}👦 family",
      "🏳\u{FE0F}\u{200D}🌈 flag",
      "🇺🇸🇯🇵",
      "1\u{FE0F}\u{20E3} #\u{FE0F}\u{20E3}",
      "👍🏽 👋🏿",
      "🧑🏻\u{200D}💻 at work",
      "\u{1F9D1}\u{200D}\u{1F91D}\u{200D}\u{1F9D1}"
    ]

    assert_same(texts)
  end

  test "every Cf code point OTP knows, alone and inside words" do
    cf = for cp <- cps(), Regex.match?(~r/\p{Cf}/u, <<cp::utf8>>), do: <<cp::utf8>>
    assert length(cf) >= 150

    assert assert_same(Enum.flat_map(cf, &[&1, "pass" <> &1 <> "word", &1 <> "e\u{301}"])) <
             length(cf) * 3
  end

  test "invalid UTF-8 is hashed as given" do
    texts = [
      <<0xFF>>,
      <<"ok", 0xE2, 0x82>>,
      <<0xED, 0xA0, 0x80>>,
      <<0xC0, 0x80, "x">>,
      <<"cafe", 0xCC>>,
      <<"\u{200B}", 0xFF>>
    ]

    assert assert_same(texts) == 0
  end

  property "random mixes of scripts, marks, format chars and bad bytes" do
    alphabet =
      member_of([
        "a",
        "é",
        "e\u{301}",
        "\u{301}",
        "\u{323}",
        "\u{1100}",
        "\u{1161}",
        "\u{11A8}",
        "가",
        "\u{200B}",
        "\u{200D}",
        "\u{AD}",
        "\u{FEFF}",
        "\u{890}",
        "日",
        "🙂",
        "\u{1F3FD}",
        "ﬁ",
        "Å",
        "Å",
        "क़",
        "क\u{93C}",
        " ",
        "\n"
      ])

    piece = one_of([alphabet, string(:utf8, max_length: 4)])

    check all(parts <- list_of(piece, max_length: 40), max_runs: 2_000) do
      text = Enum.join(parts)

      case Native.cache_digests([text], @prefixes) do
        [nil] -> :ok
        [digests] -> assert digests == elixir(text), inspect(text, base: :hex)
      end
    end
  end

  # `VectorCache.normalize/1` and `digest/2` as they were on main e5e5e3d28,
  # before this port touched the Elixir side too (`nfc_valid/1`): the oracle
  # for existing cache keys, so the NIF and the new Elixir fallback are both
  # held to the keys already stored.
  defp old_normalize(text) do
    text = IO.iodata_to_binary(text)

    nfc =
      case :unicode.characters_to_nfc_binary(text) do
        normalized when is_binary(normalized) -> normalized
        _error -> text
      end

    if String.valid?(nfc), do: String.replace(nfc, ~r/\p{Cf}/u, ""), else: nfc
  end

  # nil where main raised: `:unicode.characters_to_nfc_binary/1` raises
  # badarg (not `{:error, _, _}`) on some invalid bytes, e.g. a ZWJ emoji
  # then a stray 0x80. Such a text never got a key, so there is none to keep.
  defp old_digests(text) do
    normalized = old_normalize(text)
    Enum.map(@prefixes, &:crypto.hash(:sha256, [&1, normalized]))
  rescue
    ArgumentError -> nil
  end

  property "digests_many/2 equals main's Elixir digest on any bytes" do
    cf = for cp <- cps(), Regex.match?(~r/\p{Cf}/u, <<cp::utf8>>), do: <<cp::utf8>>

    piece =
      one_of([
        string(:utf8, max_length: 6),
        string(:printable, max_length: 6),
        binary(max_length: 4),
        member_of(cf),
        member_of([
          "\u{301}",
          "e\u{301}",
          "\u{E9}",
          "\u{1100}\u{1161}",
          "\u{AC00}",
          "\u{9C7}\u{9BE}",
          "\u{9CB}\u{9CB}",
          "a\u{34F}\u{301}",
          "\u{600}\u{FC}",
          "\u{1F468}\u{200D}\u{1F469}",
          "\u{1FAE9}",
          <<0xED, 0xA0, 0x80>>,
          <<0xC0, 0x80>>,
          <<0xE2, 0x82>>,
          <<0xF4, 0x90, 0x80, 0x80>>
        ])
      ])

    check all(parts <- list_of(piece, max_length: 30), max_runs: 3_000) do
      texts = [Enum.join(parts), parts]
      got = VectorCache.digests_many(texts, @opts)

      for {want, have} <- Enum.zip(Enum.map(texts, &old_digests/1), got), want != nil do
        assert have == want, inspect(texts, base: :hex)
      end
    end
  end

  test "digests_many/2 equals main's Elixir digest on large texts" do
    big = [
      String.duplicate("plain ascii line\n", 200_000),
      String.duplicate("caf\u{E9} \u{200B}na\u{EF}ve \u{FEFF}", 100_000),
      String.duplicate("cafe\u{301} \u{AD}", 100_000),
      String.duplicate(<<"ok ", 0xFF>>, 100_000)
    ]

    assert VectorCache.digests_many(big, @opts) == Enum.map(big, &old_digests/1)
  end

  test "digests_many/2 equals digests/2, falling back to Elixir where the NIF answers nil" do
    # U+1FAFF: unassigned in OTP 29's Unicode 17.0.
    texts = ["plain", "cafe\u{301}", "new \u{1FAFF}", <<0xFF>>, ["io", "data"]]
    assert VectorCache.digests_many(texts, @opts) == Enum.map(texts, &elixir/1)
    assert Native.cache_digests(["new \u{1FAFF}"], @prefixes) == [nil]
  end

  test "digests_many/2 splits a large batch across calls, in order" do
    texts = for i <- 1..300, do: String.duplicate("section #{i} é ", 400)
    assert :erlang.iolist_size(texts) > 1_048_576
    assert VectorCache.digests_many(texts, @opts) == Enum.map(texts, &elixir/1)
  end

  test "the pinned tables are the running OTP's (an OTP upgrade fails here)" do
    assigned = Enum.filter(cps(), &assigned?/1)
    cf = Enum.filter(cps(), &Regex.match?(~r/\p{Cf}/u, <<&1::utf8>>))
    source = File.read!("native/engram_native/src/otp_unicode.rs")

    [assigned_rs, cf_rs] =
      for name <- ["OTP_ASSIGNED", "OTP_CF"] do
        [_, body] = Regex.run(~r/#{name}: &\[\(u32, u32\)\] = &\[(.*?)\];/s, source)

        for [_, a, b] <- Regex.scan(~r/\(0x([0-9A-F]+), 0x([0-9A-F]+)\)/, body),
            cp <- String.to_integer(a, 16)..String.to_integer(b, 16),
            do: cp
      end

    assert assigned_rs == assigned
    assert cf_rs == cf
  end

  describe "memory standard" do
    test "native peak is about one normalized text, not the batch" do
      texts = for i <- 1..200, do: String.duplicate("e\u{301} #{i} ", 2_000)
      {_, peak} = Native.cache_digests_dirty_nif(texts, @prefixes)
      biggest = texts |> Enum.map(&byte_size/1) |> Enum.max()
      assert peak <= 4 * biggest + 64 * 200 + 65_536
    end

    test "no leak" do
      Engram.NativeLeak.assert_no_leak(fn ->
        Native.cache_digests_nif(["cafe\u{301} \u{200B} x"], @prefixes)
      end)
    end
  end
end
