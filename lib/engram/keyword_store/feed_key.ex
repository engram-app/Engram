defmodule Engram.KeywordStore.FeedKey do
  @moduledoc """
  What the kwsearch feed needs to re-tokenize chunk text: the user's filter
  key and the note's stemmer language. Built only while the feed is written
  (`Engram.KeywordStore.feed?/0`), and handed to the Tantivy backend alone.
  `inspect/1` never shows the key, so a crash report, a log line or an Oban
  error cannot carry it.

  `gens`: the kwsearch generations the columns are for (the written ones,
  `Tantivy.Gens.write_gens/0`, or the one a bulk load fills). Any from 2 on
  reads kwfeed v2, so the encode makes v2 columns with the word pairs and
  gen 1 gets their body section, byte-identical to today's v1 column
  (`Engram.KeywordStore.Tantivy.Ranking`).
  """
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
        gens: Engram.KeywordStore.Tantivy.Gens.write_gens()
      },
      else: nil
  end

  @doc "Whether this key's columns are encoded as kwfeed v2 (any generation from 2 on)."
  @spec v2?(t()) :: boolean()
  def v2?(%__MODULE__{gens: gens}),
    do: Enum.any?(gens, &Engram.KeywordStore.Tantivy.Ranking.v2?/1)

  @doc "The encoder's `feed:` option for this key: `:v2` (with word pairs) or `true`."
  @spec feed_mode(t()) :: true | :v2
  def feed_mode(key), do: if(v2?(key), do: :v2, else: true)
end
