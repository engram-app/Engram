defmodule Engram.KeywordIndex.LangDetectTest do
  use ExUnit.Case, async: true

  alias Engram.KeywordIndex.LangDetect
  alias Engram.Native

  # 907 texts with what the hex `lingua` NIF answered (`code`, `top`; see
  # lang_detect_golden.gen.exs) and what this detector answers (`new`).
  @golden "test/support/fixtures/lang_detect_golden.json"
          |> File.read!()
          |> Jason.decode!()

  test "detects German on a real sentence" do
    assert LangDetect.detect("die Bereitstellung wurde getestet") == :de
  end

  test "detects English on a real sentence" do
    assert LangDetect.detect("the deployment process was tested today") == :en
  end

  test "nonsense Latin text returns nil (confidence below 0.40 floor)" do
    assert LangDetect.detect("asdfghjkl qwerty zxcvbnm") == nil
  end

  test "short text and code stay raw, not a wrong stemmer" do
    # Each got a stemmer when the candidates were only the 24 stemmer
    # languages (cs, pl, nl, pt); with every Latin-script language they stay
    # under the floor, as with the hex NIF.
    for text <- ["café", "grazie", "foo_bar(baz) -> qux", "https://example.com/path?q=1"],
        do: assert(LangDetect.detect(text) == nil, text)
  end

  test "pure non-Latin text is not sent to the detector (returns nil)" do
    assert LangDetect.detect("東京都") == nil
  end

  test "reads only the first 500 characters" do
    english = String.duplicate("the deployment process was tested today ", 13)
    assert String.length(english) >= 500
    assert LangDetect.detect(english <> String.duplicate("die Bereitstellung ", 500)) == :en
  end

  describe "golden set" do
    test "covers every stemmer route, the floor and no-signal text" do
      codes = @golden |> Enum.map(& &1["code"]) |> MapSet.new()
      assert MapSet.size(codes) >= 24
      confs = for %{"top" => [_, c]} <- @golden, do: c
      assert Enum.count(confs, &(&1 >= 0.38 and &1 < 0.42)) >= 5
      assert Enum.any?(confs, &(&1 == 0.0))
    end

    test "every text gets the recorded answer" do
      mismatches =
        for %{"text" => text, "new" => want} <- @golden,
            got = LangDetect.detect(text),
            (got && Atom.to_string(got)) != want,
            do: {text, want, got}

      assert mismatches == []
    end

    test "a text the old detector gave a stemmer keeps that stemmer" do
      # The old answers read 2,000 graphemes, these 500 characters, over
      # the same candidates (every Latin-script language).
      flips =
        for %{"text" => text, "code" => old} <- @golden,
            old != nil,
            got = LangDetect.detect(text),
            (got && Atom.to_string(got)) != old,
            do: {text, old, got}

      assert flips == []
      assert Enum.count(@golden, &(&1["code"] == "en")) >= 500
    end

    test "within the sample, the top confidence matches the hex NIF" do
      # Same detector over the same text when it fits in the 500-character
      # sample. The hex NIF was not bit-stable: each call built a fresh
      # HashSet of languages, so the per-language sums ran in a different
      # order and the top confidence moved in its last bits (411 of 907
      # texts between two calls, at most 3.4e-14 over 5 reruns). Hence the
      # 1e-9 tolerance. The language itself is pinned through the stemmer
      # code by the tests above. Text with no Latin letter never reaches
      # lingua now, so it has no confidence to compare.
      mismatches =
        for %{"text" => text, "top" => [_lang, conf]} <- @golden,
            String.length(text) <= 500,
            Regex.match?(~r/\p{Latin}/u, text),
            {_code, got} = Native.lang_detect(text),
            abs(got - conf) > 1.0e-9,
            do: {text, conf, got}

      assert mismatches == []
    end

    test "no old raw text gets a stemmer" do
      assert Enum.filter(@golden, &(&1["code"] == nil and &1["new"] != nil)) == []
    end
  end

  describe "Native.lang_detect/1" do
    test "emits the NIF telemetry, always dirty" do
      ref = Engram.NativeScheduled.attach_nif_events()
      text = "the deployment process was tested today"
      assert {:en, _} = Native.lang_detect(text)
      n = byte_size(text)
      assert_receive {_, ^ref, %{input_bytes: ^n}, %{nif: :lang_detect, dirty: true}}
      :telemetry.detach(ref)
    end

    test "a call keeps no native memory once the models are loaded" do
      Native.lang_detect("warm up the models first")

      Engram.NativeLeak.assert_no_leak(fn ->
        Native.lang_detect("die Bereitstellung wurde heute getestet und nichts ist kaputt")
      end)
    end

    test "a warm call's peak is bounded by the sample, not the input" do
      Native.lang_detect("warm up the models first")
      # 1 MB of input; only the first 500 characters are read.
      text = String.duplicate("the quick brown fox jumps over the lazy dog ", 23_000)
      {_, _, peak} = Native.lang_detect_nif(text)
      assert peak <= 100_000, "#{peak} for #{byte_size(text)} B"
    end
  end
end
