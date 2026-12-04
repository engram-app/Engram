defmodule Engram.KeywordIndex.LangDetectTest do
  use ExUnit.Case, async: true

  alias Engram.KeywordIndex.LangDetect
  alias Engram.Native

  # What the hex `lingua` NIF answered for 907 texts before detection moved
  # into Engram.Native (lang_detect_golden.gen.exs says how it was made).
  @golden "test/support/fixtures/lang_detect_golden.json"
          |> File.read!()
          |> Jason.decode!()

  # The old detector was not bit-stable: every call built a fresh HashSet of
  # languages, so the per-language sums ran in a different order and the top
  # confidence moved in its last bits (411 of the 907 texts between two
  # calls; the largest move over 5 reruns was 3.4e-14). The language never
  # moved. So the language must match exactly and the confidence to 1e-9,
  # far below anything the 0.40 floor could notice.
  @tolerance 1.0e-9

  test "detects German on a real sentence" do
    assert LangDetect.detect("die Bereitstellung wurde getestet") == :de
  end

  test "detects English on a real sentence" do
    assert LangDetect.detect("the deployment process was tested today") == :en
  end

  test "nonsense Latin text returns nil (confidence below 0.40 floor)" do
    # lingua cannot confidently classify keyboard-mash; top confidence is well below 0.40.
    assert LangDetect.detect("asdfghjkl qwerty zxcvbnm") == nil
  end

  test "pure non-Latin text is not sent to the detector (returns nil)" do
    assert LangDetect.detect("東京都") == nil
  end

  describe "golden set from the hex lingua NIF" do
    test "covers every stemmer route, the floor and no-signal text" do
      codes = @golden |> Enum.map(& &1["code"]) |> MapSet.new()
      assert MapSet.size(codes) >= 24
      confs = for %{"top" => [_, c]} <- @golden, do: c
      assert Enum.count(confs, &(&1 >= 0.38 and &1 < 0.42)) >= 5
      assert Enum.any?(confs, &(&1 == 0.0))
    end

    test "the top language and confidence match" do
      mismatches =
        for %{"text" => text, "top" => [lang, conf]} <- @golden,
            {got_lang, got_conf} = Native.lang_detect(text),
            # At confidence 0 every language ties and lingua leaves them unsorted.
            (conf > 0 and Atom.to_string(got_lang) != lang) or
              abs(got_conf - conf) > @tolerance,
            do: {text, [lang, conf], {got_lang, got_conf}}

      assert mismatches == []
    end

    test "detect/1 routes every text to the same stemmer" do
      mismatches =
        for %{"text" => text, "code" => code} <- @golden,
            got = LangDetect.detect(text),
            (got && Atom.to_string(got)) != code,
            do: {text, code, got}

      assert mismatches == []
    end
  end

  describe "Native.lang_detect/1" do
    test "emits the NIF telemetry, always dirty" do
      ref = Engram.NativeScheduled.attach_nif_events()
      assert {:english, _} = Native.lang_detect("hello there")
      assert_receive {_, ^ref, %{input_bytes: 11}, %{nif: :lang_detect, dirty: true}}
      :telemetry.detach(ref)
    end

    test "a call keeps no native memory once the models are loaded" do
      Native.lang_detect("warm up the models first")

      Engram.NativeLeak.assert_no_leak(fn ->
        Native.lang_detect("die Bereitstellung wurde heute getestet und nichts ist kaputt")
      end)
    end

    test "a warm call's peak is a few times the sample" do
      Native.lang_detect("warm up the models first")
      text = String.duplicate("the quick brown fox jumps over the lazy dog ", 46)
      {_, peak} = Native.lang_detect_nif(text)
      assert peak <= 50 * byte_size(text) + 100_000, "#{peak} for #{byte_size(text)} B"
    end
  end
end
