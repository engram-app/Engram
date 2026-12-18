defmodule Engram.KeywordIndex.Batches do
  @moduledoc """
  Bounded keyword NIF calls, shared by every caller that tokenizes a note's
  texts (the sparse encode, `Engram.KeywordIndex.QdrantSparse`, and the
  kwsearch feed, `Engram.Native.keyword_feed_terms/3`).

  Each call runs on a dirty CPU scheduler, which cannot be preempted and is
  shared with lang_detect and md_outline (prod has ONE). 256 chunks of at
  most 2 KB keeps a call well under a second; the token -> dim memo just
  restarts per batch, so the output does not change.

  And at most `@bytes_per_call` bytes of text: the memo spans the call, so a
  call over merged (30 KB) or floor (1 MiB) documents held every term of all
  of them at once. 256 KiB keeps one call, which holds the one dirty
  scheduler, a quarter of the old 1 MiB; a text over it still goes alone
  (one call, never split).

  A text may be iodata (a merged chunk's `context_text`, built so the note
  is not copied whole, `Engram.Indexing` merge_group): the NIFs take
  binaries, so each batch is flattened only when it is reached.
  """

  @docs_per_call 256
  @bytes_per_call 262_144

  @doc """
  `texts` as a lazy stream of batches of binaries, in order: at most
  #{@docs_per_call} texts and #{@bytes_per_call} bytes each, a bigger text
  alone. One batch is flattened at a time.
  """
  @spec binaries([iodata()]) :: Enumerable.t()
  def binaries(texts) do
    texts
    |> Stream.chunk_while({[], 0, 0}, &add/2, &flush/1)
    |> Stream.map(fn batch -> Enum.map(batch, &IO.iodata_to_binary/1) end)
  end

  defp add(text, {batch, count, bytes}) do
    size = IO.iodata_length(text)

    if batch != [] and (count == @docs_per_call or bytes + size > @bytes_per_call),
      do: {:cont, Enum.reverse(batch), {[text], 1, size}},
      else: {:cont, {[text | batch], count + 1, bytes + size}}
  end

  defp flush({[], _, _}), do: {:cont, {[], 0, 0}}
  defp flush({batch, _, _}), do: {:cont, Enum.reverse(batch), {[], 0, 0}}
end
