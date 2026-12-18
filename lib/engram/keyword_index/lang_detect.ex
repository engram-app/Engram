defmodule Engram.KeywordIndex.LangDetect do
  @moduledoc """
  Which Snowball stemmer a note (or a search query) gets: a stemmer code
  (`:en`, `:de`, ...) or nil for raw (unstemmed) tokens.

  The work is `Engram.Native.lang_detect/1` (lingua-rs in our NIF; the
  rules live in native/engram_native/src/lang_detect.rs):

    * text with no Latin-script letter gets nil (CJK and other scripts are
      routed elsewhere);
    * only the first 500 characters are classified;
    * the candidates are every Latin-script language (49); one without a
      stemmer gets nil;
    * a top confidence under 0.40 gets nil.

  Before #lang-detect-once this went through the hex `lingua` NIF, which
  built a new detector over the same 49 languages on every call and
  classified 2,000 graphemes.

  ## Memory: low accuracy mode

  lingua keeps its n-gram models in process-global maps inside the NIF,
  loaded per language on first use, then resident for the node's lifetime
  (one load, shared by every caller). Low accuracy mode loads trigram models
  only: ~55 MB measured for all Latin-script languages (2026-08-18). Full accuracy loaded ~945 MB on prod (2026-07-03) and
  OOM-crash-looped the then 1 GB task (#891/#892). Our NIF allocates through
  the BEAM, so the models show in `:erlang.memory(:system)`.

  ## Queries and kwsearch generations

  A query always gets a language (`for_query/1`: `:en` when none is
  detected), and the tokenizer stems a Cyrillic, Greek or Arabic token by
  its script (`ru`, `el`, `ar`) whenever some language is set. A note with
  no Latin-script language is nil, so in kwsearch gen 1 and the sparse
  store its tokens stay raw while a query's get stems: they never meet.
  From gen 2 on (`Tantivy.Gens.v2?/1`) a note gets its own stemmer from
  the same detection (`detect_gens/1`, lang_detect.rs `vnext`): gen 1's
  when it has one; else `:id` when lingua's top answer is Malay at 0.60 or
  more (Malay has no stemmer; a query gets the same, `for_query_gens/1`);
  else `:script` (tokenizer.rs `SCRIPT_ONLY`): Cyrillic, Greek and Arabic
  tokens stemmed by their script, every other token raw, the same stems a
  query makes. A rule on the script, not more lingua models: it costs no
  memory, and a query is too short to tell Russian from Serbian or
  Ukrainian anyway (every Cyrillic token stems as `ru` on both sides).
  """

  alias Engram.Native

  @spec detect(String.t()) :: atom() | nil
  def detect(text) when is_binary(text), do: text |> Native.lang_detect() |> elem(0)

  @doc "A search query's stemmer: the detected one, else `:en`."
  @spec for_query(String.t()) :: atom()
  def for_query(query) when is_binary(query), do: detect(query) || :en

  @doc """
  `{gen 1 stemmer, gen 2 stemmer}` for a note, from one detection: gen 1's
  is `detect/1`'s (also the sparse store's); gen 2's is never nil (`:id`
  for confident Malay, `:script` where gen 1 has none).
  """
  @spec detect_gens(String.t()) :: {atom() | nil, atom()}
  def detect_gens(text) when is_binary(text), do: Native.lang_detect_gens(text)

  @doc """
  `{gen 1 stemmer, gen 2 stemmer}` for a search query. Gen 1's is
  `for_query/1`'s; gen 2's differs only for confident Malay (`:id`, the
  stems a Malay note has in gen 2). A query with no stemmer keeps the `:en`
  fallback in both, which already stems by script like `:script`.
  """
  @spec for_query_gens(String.t()) :: {atom(), atom()}
  def for_query_gens(query) when is_binary(query) do
    case detect_gens(query) do
      {nil, :id} -> {:en, :id}
      {nil, _script} -> {:en, :en}
      {code, _same} -> {code, code}
    end
  end

  @doc """
  Load the language models now. The first detection loads them (tens of MB
  on a `DirtyCpu` scheduler); without this, the first note indexed after a
  deploy pays that while a user waits.
  """
  @spec warmup() :: :ok
  def warmup do
    _ = detect("The quick brown fox jumps over the lazy dog.")
    :ok
  end
end
