defmodule Engram.KeywordIndex.LangDetect do
  @moduledoc """
  Which Snowball stemmer a note (or a search query) gets: a stemmer code
  (`:en`, `:de`, ...) or nil for raw (unstemmed) tokens.

  The work is `Engram.Native.lang_detect/1` (lingua-rs in our NIF; the
  rules live in native/engram_native/src/lang_detect.rs):

    * text with no Latin-script letter gets nil (CJK and other scripts are
      routed elsewhere);
    * only the first 500 characters are classified;
    * the candidates are the 24 languages we have a stemmer for, so text in
      another language picks the nearest of them or falls under the floor;
    * a top confidence under 0.40 gets nil.

  Before #lang-detect-once this went through the hex `lingua` NIF, which
  built a detector over all ~50 Latin-script languages on every call and
  classified 2,000 graphemes.

  ## Memory: low accuracy mode

  lingua keeps its n-gram models in process-global maps inside the NIF,
  loaded per language on first use, then resident for the node's lifetime
  (one load, shared by every caller). Low accuracy mode loads trigram models
  only: ~55 MB measured for all Latin-script languages (2026-08-18), less for
  the 24 we keep. Full accuracy loaded ~945 MB on prod (2026-07-03) and
  OOM-crash-looped the then 1 GB task (#891/#892). Our NIF allocates through
  the BEAM, so the models show in `:erlang.memory(:system)`.
  """

  alias Engram.Native

  @spec detect(String.t()) :: atom() | nil
  def detect(text) when is_binary(text), do: text |> Native.lang_detect() |> elem(0)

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
