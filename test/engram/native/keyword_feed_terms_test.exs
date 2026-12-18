defmodule Engram.Native.KeywordFeedTermsTest do
  # The kwsearch feed's tokenize (`Engram.Native.keyword_feed_terms/3`) runs
  # on the one prod dirty CPU scheduler. It must take the sparse encode's
  # bounded batches (`Engram.KeywordIndex.Batches`), not a whole note per
  # call, and flatten iodata (a merged chunk's `context_text`) per batch.
  use ExUnit.Case, async: true

  alias Engram.Native

  @key :binary.copy(<<7>>, 32)

  defp one_by_one(texts),
    do: Enum.flat_map(texts, &Native.keyword_feed_terms([&1], @key, :en))

  test "a note is fed at most 256 texts per NIF call, iodata flattened" do
    ref = Engram.NativeScheduled.attach_nif_events()
    texts = for i <- 1..300, do: ["chunk #{i} ", "ferritin text"]

    terms = Native.keyword_feed_terms(texts, @key, :en)

    first = :erlang.iolist_size(Enum.take(texts, 256))
    rest = :erlang.iolist_size(Enum.drop(texts, 256))
    assert_receive {_, ^ref, %{input_bytes: ^first}, %{nif: :keyword_feed}}
    assert_receive {_, ^ref, %{input_bytes: ^rest}, %{nif: :keyword_feed}}

    assert terms == one_by_one(texts), "batching must not change any text's terms"
  end

  test "a call holds at most 256 KiB of text; a bigger text goes alone" do
    ref = Engram.NativeScheduled.attach_nif_events()
    word = fn i, n -> String.duplicate("w#{i} ", div(n, 3) + 1) |> binary_part(0, n) end
    texts = [word.(1, 100_000), [word.(2, 100_000)], word.(3, 100_000), word.(4, 300_000)]

    assert length(Native.keyword_feed_terms(texts, @key, nil)) == 4

    for n <- [200_000, 100_000, 300_000],
        do: assert_receive({_, ^ref, %{input_bytes: ^n}, %{nif: :keyword_feed}})
  end
end
