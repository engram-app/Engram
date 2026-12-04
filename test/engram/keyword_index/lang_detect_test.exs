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

  test "keyboard mash now gets a stemmer, not nil" do
    # Behaviour change (#lang-detect-once): with only the 24 stemmer
    # languages as candidates, their confidences no longer share the mass
    # of ~25 other languages, and this lands over the 0.40 floor. The hex
    # detector (all Latin languages) answered nil.
    assert LangDetect.detect("asdfghjkl qwerty zxcvbnm") == :no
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
      # The old answers came from all ~50 Latin languages over 2,000
      # graphemes; these from the 24 stemmer languages over 500 characters.
      # All 648 texts the old one routed to a stemmer (English, German,
      # French and every other one) keep it. What changed is only old nil
      # (raw) texts: see the next test.
      flips =
        for %{"text" => text, "code" => old} <- @golden,
            old != nil,
            got = LangDetect.detect(text),
            (got && Atom.to_string(got)) != old,
            do: {text, old, got}

      assert flips == []
      assert Enum.count(@golden, &(&1["code"] == "en")) >= 500
    end

    test "old raw texts that now get a stemmer are the documented 183" do
      # Short queries, code, unmapped languages and word salad: under the
      # floor among ~50 candidates, over it among 24. No floor separates
      # them from real detections (lang_detect_sample_agreement in
      # lang_detect.rs prints the sweep), so they are counted here to make
      # any further drift a deliberate change.
      moved = Enum.count(@golden, &(&1["code"] == nil and &1["new"] != nil))
      assert moved == 183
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
