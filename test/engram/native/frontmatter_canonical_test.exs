defmodule Engram.Native.FrontmatterCanonicalTest do
  # async: false: the leak test reads a process-wide counter.
  use ExUnit.Case, async: false

  import Bitwise

  alias Engram.Notes.Frontmatter

  # The canonical frontmatter block (#3036) is rendered in Rust
  # (native/engram_core/src/frontmatter_emit.rs). content_hash is taken over
  # it, so it must stay byte-identical to the Ymlr render it replaced: Ymlr is
  # kept as a test-only dependency to be the live oracle here. The places
  # the canonical form chooses instead of following the BEAM (object keys in
  # bytewise order past 32 keys, JSON deeper than 64 levels, map keys with a
  # line break, which Ymlr writes as Elixir's inspect/1, sometimes a
  # `<<9, ...>>` byte list, and text Ymlr writes in a form that does
  # not read back, #3140) are excluded from the diff and pinned in the Rust
  # tests and the fixture.

  @fixture "native/engram_core/fixtures/frontmatter_canonical.json"
           |> File.read!()
           |> Jason.decode!()

  @cases String.to_integer(System.get_env("ENGRAM_FM_CASES", "3000"))

  # Frontmatter.emit_key/2 as it was before #3036: Ymlr over the decoded
  # value, or the string itself when the value is not JSON.
  defp ymlr(key, json) do
    value =
      case Jason.decode(json) do
        {:ok, decoded} -> decoded
        {:error, _} -> json
      end

    Ymlr.document!(%{key => value}, sort_maps: false) |> String.replace_prefix("---\n", "")
  end

  defp native(key, json), do: Frontmatter.emit([key], %{key => json})

  @exact ~w(~ ? - null Null NULL y Y n N yes Yes YES no No NO true True TRUE false
            False FALSE on On ON off Off OFF nULL tRUE yES) ++ [""]

  @prefixes [" ", "\t", "!", "&", "*", "{", "}", "[", "]", ",", "#", "|", ">", "@", "`"] ++
              ["\"", "- ", ": ", ":{", "%", "? ", "0b", "0o", "0x", ".inf", ".Inf", ".INF"] ++
              ["+.inf", "+.Inf", "-.inf", "-.INF", ".nan", ".Nan", ".NAN", "'", "-", ":", "?"]

  @alphabet String.graphemes("ab Zxy09.-+eE:#'\"\\,[]{}!&*|>@`%~?_/") ++
              ["\n", "\t", "\r", "\u00A0", "\u0085", "\u2028", "\u2029", "\u0001", "\u0007"] ++
              ["\u001B", "\u007F", "\u0080", "\u009F", "\u00FF", "é", "日", "😀", "\uFEFF"] ++
              ["\uFFFE", "\u000B", "\u000C", "\u0000", "\u0100", "\u{10FFFF}", " #", ": "]

  @numeric ~w(0 1 -1 +1 007 1.5 -1.5 1. .5 1e5 1E5 1e+5 1e-5 1.5e10 1e 1e+ 1.5.5 1e5e5
              123456789012345678901234567890 1_000 0x1F 1,000 -0 +0 1e99 1e100 1e999
              1e-400 1e400 1e308 1e309 2e-308) ++ [String.duplicate("9", 400)]

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)

  defp rand_string(max) do
    for(_ <- 0..:rand.uniform(max), do: pick(@alphabet)) |> Enum.join()
  end

  defp string do
    case :rand.uniform(10) do
      1 -> pick(@exact)
      2 -> pick(@prefixes) <> rand_string(4)
      3 -> pick(@numeric)
      4 -> pick(@numeric) <> pick(["", " ", ":", "x", "\n"])
      5 -> multiline()
      6 -> "\n"
      _ -> rand_string(8)
    end
  end

  defp multiline do
    Enum.map_join(1..:rand.uniform(4), "\n", fn _ -> rand_string(3) end) <>
      pick(["", "\n", "\n\n", "\n\n\n"])
  end

  # Floats over Erlang's short-format boundaries: every magnitude, integral
  # values around 2^53, and shortest-digit counts from 1 to 17.
  defp float do
    case :rand.uniform(4) do
      1 -> pick([1.5, -0.0, 0.0, 1.0e20, 0.1, 9_007_199_254_740_992.0, 4_503_599_627_370_497.0])
      2 -> :rand.uniform() * :math.pow(10, :rand.uniform(44) - 22)
      3 -> Float.round(:rand.uniform() * 1000, :rand.uniform(6))
      _ -> :rand.uniform(1 <<< 60) * 1.0 * pick([1, -1, 0.5, 1.0e-10, 1.0e10])
    end
  end

  defp value(depth \\ 0) do
    case :rand.uniform(if depth > 2, do: 6, else: 9) do
      n when n <= 3 -> string()
      4 -> pick([true, false, nil])
      5 -> pick([0, 1, -5, 42, 1_234_567_890_123, 98_765_432_109_876_543_210_123])
      6 -> float()
      7 -> for _ <- 1..:rand.uniform(4), do: value(depth + 1)
      8 -> pick([[], %{}, [nil, ""], [[]], [%{}]])
      _ -> Map.new(1..pick([1, 2, 3, 5, 32]), fn _ -> {string(), value(depth + 1)} end)
    end
  end

  defp pair do
    key =
      case :rand.uniform(6) do
        1 -> string()
        2 -> multiline()
        _ -> pick(~w(title tags aliases a b))
      end

    json =
      case :rand.uniform(20) do
        1 ->
          pick(["not json", "{bad", "1.0", "-0", "1e400", " \"x\" ", ""])

        2 ->
          pick([~s({"a":1,"a":2}), ~s([1,{"b":2,"b":[3]}]), "1E2", "-0.0", " [ 1 , 2 ] "])

        _ ->
          Jason.encode!(value())
      end

    {key, json}
  end

  # A map key with a line break anywhere in the pair: Ymlr inspects it.
  defp multiline_key?(key, json) do
    String.contains?(key, "\n") or
      case Jason.decode(json) do
        {:ok, term} -> nested_multiline_key?(term)
        _ -> false
      end
  end

  defp nested_multiline_key?(m) when is_map(m),
    do: Enum.any?(m, fn {k, v} -> String.contains?(k, "\n") or nested_multiline_key?(v) end)

  defp nested_multiline_key?(l) when is_list(l), do: Enum.any?(l, &nested_multiline_key?/1)
  defp nested_multiline_key?(_), do: false

  # Whether YAML gives `json` under `key` back from `block`. The emit may
  # differ from Ymlr only where Ymlr's own text does not (#3140, #3165).
  defp reads_back?(block, key, json) do
    want =
      case Jason.decode(json) do
        {:ok, term} -> term
        _ -> json
      end

    not js_misreads?(block) and YamlElixir.read_from_string(block) == {:ok, %{key => want}}
  end

  # What yamerl reads back and the web and plugin do not: a raw control char,
  # and a number past the largest double (Infinity there).
  defp js_misreads?(block),
    do: block =~ ~r/[\x00-\x08\x0B-\x1F\x7F]|(^|[ ])[-+]?\d+(\.\d+)?[eE]\+?\d{3,}(:|$)/m

  defp mismatches(pairs) do
    pairs
    |> Enum.reject(fn {k, v} -> multiline_key?(k, v) end)
    |> Enum.flat_map(fn {k, v} ->
      got = native(k, v)
      want = ymlr(k, v)
      if got == want or not reads_back?(want, k, v), do: [], else: [{k, v, got, want}]
    end)
  end

  describe "byte-identical to Ymlr" do
    test "on generated keys and values" do
      :rand.seed(:exsss, {3036, 12, 17})
      pairs = for _ <- 1..(@cases * 5), do: pair()
      assert mismatches(pairs) |> Enum.take(10) == []
    end

    test "on the realistic shapes" do
      pairs = [
        {"title", ~s("My note: a test")},
        {"tags", ~s(["alpha","beta"])},
        {"created", ~s("2024-01-15")},
        {"published", "true"},
        {"rating", "4"},
        {"score", "4.5"},
        {"empty", "null"},
        {"nested", ~s({"b":[1,{"c":"d"}],"a":"x"})},
        {"multi", ~s("line one\\nline two\\n")}
      ]

      assert mismatches(pairs) == []
    end

    test "for every float Erlang prints, across magnitudes" do
      :rand.seed(:exsss, {3036, 1, 1})
      floats = for _ <- 1..(@cases * 3), do: float()
      bad = for f <- floats, json = Jason.encode!(f), native("k", json) != ymlr("k", json), do: f
      assert Enum.take(bad, 10) == []
    end
  end

  describe "where the canonical form differs from Ymlr" do
    test "a key with a line break is double-quoted YAML that reads back as itself" do
      for key <- ["a\nb", "a\tb\n", "\u0001x\ny", "q\"uote\n", "\u2028\nz"] do
        out = Frontmatter.emit([key], %{key => "1"})
        assert {:ok, %{^key => 1}} = YamlElixir.read_from_string(out), inspect(out)
      end
    end

    # Jason refuses it, which used to put the raw JSON in the note. U+FFFD is
    # what a JS client writes for it too, so no two writers disagree.
    test "half an emoji, which a JS string can hold, becomes U+FFFD" do
      assert Frontmatter.emit(["k"], %{"k" => ~S("a\ud83d b")}) == "k: a\uFFFD b\n"
      assert Frontmatter.emit(["k"], %{"k" => ~S(["\ude00"])}) == "k:\n  - \uFFFD\n"
    end

    test "text and keys that start with `:,` `:[` `:]` or `:}` read back as themselves (#3140)" do
      for s <- [":,", ":[x", ":]it's", ":}\"q\""], value <- [s, [s], %{s => s}] do
        out = Frontmatter.emit([s, "t"], %{s => Jason.encode!(value), "t" => "1"})
        assert YamlElixir.read_from_string(out) == {:ok, %{s => value, "t" => 1}}, inspect(out)
      end
    end

    test "multi-line text that starts indented reads back as itself (#3140)" do
      for text <- ["  a\nb\n", "\n  a\nb", "   \nx", " \n ", "  a\n \n\n", " \"q\"\n\\\t\r\n"],
          value <- [text, [text], %{"n" => text}, [%{"n" => [text, "z"]}]] do
        out = Frontmatter.emit(["k", "t"], %{"k" => Jason.encode!(value), "t" => "1"})
        assert YamlElixir.read_from_string(out) == {:ok, %{"k" => value, "t" => 1}}, inspect(out)
        assert {:ok, ["k", "t"], values, raws} = Frontmatter.parse_for_ingest(out)
        assert Jason.decode!(values["k"]) == value
        assert raws == %{}
      end
    end
  end

  describe "the shared fixture (plugin and web assert the same file)" do
    test "every case renders as committed" do
      for %{"name" => name, "order" => order, "values" => values, "block" => block} = c <-
            @fixture do
        assert Frontmatter.emit(order, values, Map.get(c, "raws", %{})) == block, name
      end
    end

    test "unique_order/1 is the Rust rule: deduping first changes nothing" do
      for %{"name" => name, "order" => order, "values" => values} = c <- @fixture do
        raws = Map.get(c, "raws", %{})

        assert Frontmatter.emit(Frontmatter.unique_order(order), values, raws) ==
                 Frontmatter.emit(order, values, raws),
               name
      end

      assert Frontmatter.unique_order(~w(b a b c a)) == ~w(b a c)
    end

    test "the duplicated-key and flow-list buckets come out canonical" do
      assert Frontmatter.emit(
               ~w(tags reviewed tags reviewed),
               %{"tags" => ~s(["a","b"]), "reviewed" => "true"}
             ) == "tags:\n  - a\n  - b\nreviewed: true\n"
    end
  end

  describe "values the CRDT can hold that are not JSON strings" do
    test "a term is JSON-encoded, one that cannot be is inspected, raws still win" do
      assert Frontmatter.emit(~w(a b c), %{"a" => 5, "b" => {:ref, 1}, "c" => ["x"]}) ==
               "a: 5\nb: {:ref, 1}\nc:\n  - x\n"

      assert Frontmatter.emit(~w(b), %{"b" => {:ref, 1}}, %{"b" => "b: raw"}) == "b: raw\n"
    end

    test "a non-binary order entry is skipped, invalid UTF-8 is read lossily" do
      assert Frontmatter.emit([:x, "a"], %{"a" => "1"}) == "a: 1\n"
      out = Frontmatter.emit(["a"], %{"a" => "\"\xff\""})
      assert String.valid?(out)
    end
  end

  describe "memory standard" do
    test "native peak stays bounded on large values" do
      for {order, values} <- [
            {["big"], %{"big" => Jason.encode!(String.duplicate("line of text\n", 100_000))}},
            {["list"], %{"list" => Jason.encode!(Enum.map(1..100_000, &"item #{&1}"))}},
            {Enum.map(1..20_000, &"key#{&1}"),
             Map.new(1..20_000, &{"key#{&1}", Jason.encode!("value #{&1}")})}
          ] do
        bytes = :erlang.iolist_size([order, Map.values(values), Map.keys(values)])

        {_out, peak} =
          Engram.Native.frontmatter_emit_dirty_nif(order, Map.to_list(values), [])

        assert peak <= 10 * bytes, "#{peak} for #{bytes}"
      end
    end

    test "repeated calls leak nothing" do
      values = [{"title", ~s("T: x")}, {"tags", ~s(["a",{"b":null}])}, {"f", "1.5"}, {"x", "bad"}]
      order = ~w(title tags f x tags)

      Engram.NativeLeak.assert_no_leak(fn ->
        Engram.Native.frontmatter_emit_nif(order, values, [{"r", "r: [a"}])
      end)
    end

    test "up to 16 KB renders on the calling scheduler, more goes dirty" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :nif, :call, :stop]])
      Frontmatter.emit(["a"], %{"a" => Jason.encode!(String.duplicate("x", 16_000))})
      assert_receive {_, ^ref, _, %{nif: :frontmatter_emit, dirty: false}}
      Frontmatter.emit(["a"], %{"a" => Jason.encode!(String.duplicate("x", 17_000))})
      assert_receive {_, ^ref, _, %{nif: :frontmatter_emit, dirty: true}}
    end
  end
end
