defmodule Engram.KeywordStore.FeedKey do
  @moduledoc """
  What the kwsearch feed needs to re-tokenize chunk text: the user's filter
  key and the note's stemmer language. Built only while the feed is written
  (`Engram.KeywordStore.feed?/0`), and handed to the Tantivy backend alone.
  `inspect/1` never shows the key, so a crash report, a log line or an Oban
  error cannot carry it.

  `v2`: the feed's generation reads kwfeed v2, so each column also carries
  the chunk's word pairs (`Engram.KeywordStore.Tantivy.Ranking`).
  """
  @derive {Inspect, only: [:language, :v2]}
  @enforce_keys [:filter_key]
  defstruct [:filter_key, :language, v2: false]

  @type t :: %__MODULE__{
          filter_key: binary(),
          language: String.t() | atom() | nil,
          v2: boolean()
        }

  @doc "A key for the feed, or nil while it is off (callers build nothing then)."
  @spec new(binary(), String.t() | atom() | nil) :: t() | nil
  def new(filter_key, language) do
    alias Engram.KeywordStore.Tantivy

    if Engram.KeywordStore.feed?(),
      do: %__MODULE__{
        filter_key: filter_key,
        language: language,
        v2: Tantivy.Ranking.v2?(Tantivy.Feed.index_set())
      },
      else: nil
  end

  @doc "The encoder's `feed:` option for this key: `:v2` (with word pairs) or `true`."
  @spec feed_mode(t()) :: true | :v2
  def feed_mode(%__MODULE__{v2: true}), do: :v2
  def feed_mode(%__MODULE__{}), do: true
end
