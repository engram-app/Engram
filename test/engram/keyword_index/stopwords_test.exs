defmodule Engram.KeywordIndex.StopwordsTest do
  use ExUnit.Case, async: true

  alias Engram.KeywordIndex.Stopwords

  # The list lives in one file the Rust word-pair rule also reads
  # (`native/engram_native/src/stopwords_en.txt`): the module must hold
  # exactly that file's words, in its order.
  test "the list is the shared file's words" do
    file =
      Path.expand("../../../native/engram_native/src/stopwords_en.txt", __DIR__)
      |> File.read!()
      |> String.split()

    assert Stopwords.words() == file
    assert length(file) == 124
    assert "the" in file and "yourselves" in file
    assert Stopwords.drop("The cat of the hat") == "cat hat"
  end
end
