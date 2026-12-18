defmodule Engram.KeywordStore.FeedKey do
  @moduledoc """
  What the kwsearch feed needs to re-tokenize chunk text: the user's filter
  key and the note's stemmer language. Built only while the feed is written
  (`Engram.KeywordStore.feed?/0`), and handed to the Tantivy backend alone.
  `inspect/1` never shows the key, so a crash report, a log line or an Oban
  error cannot carry it.

  `gens`: the kwsearch generations the columns are for (the written ones,
  `Tantivy.Gens.write_gens/0`, or the one a bulk load fills). Any from 2 on
  reads kwfeed v2, so the encode makes v2 columns with the word pairs, and
  tokenize with `vnext_language` instead of `language` (`language/2`). Gen
  1 gets today's v1 column, byte for byte (`Tantivy.feed_terms/2`).

  `language` and `vnext_language` are a note's `LangDetect.detect_gens/1`;
  a nil `vnext_language` means `language` in every generation.
  """
  alias Engram.KeywordStore.Tantivy.Gens

  @derive {Inspect, only: [:language, :vnext_language, :gens]}
  @enforce_keys [:filter_key]
  defstruct [:filter_key, :language, :vnext_language, gens: [1]]

  @type language :: String.t() | atom() | nil
  @type t :: %__MODULE__{
          filter_key: binary(),
          language: language(),
          vnext_language: language(),
          gens: [pos_integer()]
        }

  @doc """
  A key for the feed, or nil while it is off (callers build nothing then).
  `languages`: the note's `{gen 1, gen 2}` stemmers (`LangDetect.detect_gens/1`).
  """
  @spec new(binary(), {language(), language()}) :: t() | nil
  def new(filter_key, {language, vnext_language}) do
    if Engram.KeywordStore.feed?(),
      do: %__MODULE__{
        filter_key: filter_key,
        language: language,
        vnext_language: vnext_language,
        gens: Gens.write_gens()
      },
      else: nil
  end

  @doc "The stemmer generation `gen`'s column is tokenized with."
  @spec language(t(), pos_integer()) :: language()
  def language(%__MODULE__{language: language, vnext_language: vnext}, gen),
    do: if(vnext && Gens.v2?(gen), do: vnext, else: language)

  @doc """
  Whether every generation tokenizes with `language`, so the sparse
  encode's own counting pass makes every column (review #13). False for a
  note with no language while a generation from 2 on is written: those
  columns are tokenized from the text (`Tantivy.feed_terms/2`).
  """
  @spec one_language?(t()) :: boolean()
  def one_language?(%__MODULE__{gens: gens} = key),
    do: Enum.all?(gens, &(language(key, &1) == key.language))

  @doc "Whether this key's columns are encoded as kwfeed v2 (any generation from 2 on)."
  @spec v2?(t()) :: boolean()
  def v2?(%__MODULE__{gens: gens}),
    do: Enum.any?(gens, &Gens.v2?/1)

  @doc "The encoder's `feed:` option for this key: `:v2` (with word pairs) or `true`."
  @spec feed_mode(t()) :: true | :v2
  def feed_mode(key), do: if(v2?(key), do: :v2, else: true)
end
