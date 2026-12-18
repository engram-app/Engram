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
  may tokenize with another stemmer than `language` (`language/2`). Gen 1
  gets today's v1 column, byte for byte (`Tantivy.feed_terms/2`).
  """
  alias Engram.KeywordIndex.LangDetect
  alias Engram.KeywordStore.Tantivy.Gens

  @derive {Inspect, only: [:language, :gens]}
  @enforce_keys [:filter_key]
  defstruct [:filter_key, :language, gens: [1]]

  @type t :: %__MODULE__{
          filter_key: binary(),
          language: String.t() | atom() | nil,
          gens: [pos_integer()]
        }

  @doc "A key for the feed, or nil while it is off (callers build nothing then)."
  @spec new(binary(), String.t() | atom() | nil) :: t() | nil
  def new(filter_key, language) do
    if Engram.KeywordStore.feed?(),
      do: %__MODULE__{
        filter_key: filter_key,
        language: language,
        gens: Gens.write_gens()
      },
      else: nil
  end

  @doc "The stemmer generation `gen`'s column is tokenized with (`LangDetect.for_gen/2`)."
  @spec language(t(), pos_integer()) :: String.t() | atom() | nil
  def language(%__MODULE__{language: language}, gen), do: LangDetect.for_gen(language, gen)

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
