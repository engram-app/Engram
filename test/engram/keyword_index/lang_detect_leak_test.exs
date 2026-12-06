defmodule Engram.KeywordIndex.LangDetectLeakTest do
  # async: false: reads the process-wide native heap counter, which every
  # NIF call in a concurrent test module moves (#2818).
  use ExUnit.Case, async: false

  alias Engram.Native

  test "a call keeps no native memory once the models are loaded" do
    Native.lang_detect("warm up the models first")

    Engram.NativeLeak.assert_no_leak(fn ->
      Native.lang_detect("die Bereitstellung wurde heute getestet und nichts ist kaputt")
    end)
  end
end
