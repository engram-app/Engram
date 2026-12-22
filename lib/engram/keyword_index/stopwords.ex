defmodule Engram.KeywordIndex.Stopwords do
  @moduledoc """
  The one English stopword list (NLTK's English list without contractions):
  the name_terms leg's match gate (`Engram.Search.NameTerms`) drops these
  query words before it requires every remaining word in a name. Words of
  any length that are not on the list are kept (no length rule).

  The sparse keyword leg keeps stopwords on purpose (BM25's idf already
  discounts them), so it does not use this list. kwsearch gen 2 skips a word
  pair whose two words are both on it (`tokenizer::pair_kept` in
  `engram_native`, which reads the same file).
  """

  alias Engram.KeywordIndex.Tokenizer

  # One list for both sides: the Rust word-pair rule (`tokenizer::pair_kept`)
  # reads the same file, so the name gate and the pair rule never drift.
  @words_file Path.expand("../../../native/engram_native/src/stopwords_en.txt", __DIR__)
  @external_resource @words_file
  @words @words_file |> File.read!() |> String.split()

  @set MapSet.new(@words)

  # What the tokenizer leaves of an English contraction after the
  # apostrophe ("alex's" -> "alex", "s"; "don't" -> "don", "t").
  @contraction_fragments ~w(s t d ll re ve m)

  @doc "The list, lowercase."
  @spec words() :: [String.t()]
  def words, do: @words

  @doc """
  The tokens an apostrophe splits off a contraction: #{Enum.join(~w(s t d ll re ve m), ", ")}.
  Kept apart from `words/0`: only the name leg drops them, and only after
  an apostrophe (a lone "s" or "2" elsewhere is a real word).
  """
  @spec contraction_fragments() :: [String.t()]
  def contraction_fragments, do: @contraction_fragments

  @doc """
  `text`'s words (the keyword tokenizer's raw tokens: NFKC, lowercase) with
  the stopwords removed, joined by spaces. "" when every word is a stopword.
  """
  @spec drop(String.t()) :: String.t()
  def drop(text) do
    text
    |> Tokenizer.tokens(nil)
    |> Enum.reject(&MapSet.member?(@set, &1))
    |> Enum.join(" ")
  end
end
