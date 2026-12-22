defmodule Engram.Native.FrontmatterRoundTripTest do
  @moduledoc """
  Text the canonical emit writes must read back as the same text, whatever it
  holds: a save reads the block again, so a text the emit leaves unquoted when
  YAML reads it as something else is changed or lost (#3140, #3165). When this
  fails, fix the rule in `plain_reads_back` / `literal_reads_back`
  (native/engram_core/src/frontmatter_emit.rs), not the one text.
  """
  use ExUnit.Case, async: true

  alias Engram.Notes.Frontmatter

  # What YAML gives a meaning to, plus the letters its numbers and words use.
  @hostile String.graphemes(" \t\r\n#:-?,[]{}.+&*!|>'\"%@`~=<\\") ++
             String.graphemes("01exoNaif") ++ ["é", "😀", "\uFEFF", "\u0085"]

  # Every text over these is tried, up to four characters.
  @structure String.graphemes(" \t\r\n#:-.1a")

  @words ~w(null true no 1.5 1e400 .inf -.INF +.Inf .nan .NaN .NAN --- ... << 0x1F -0o7
            2024-01-15 10:30) ++ ["--- x", "... x", "- x", "? x", "a: x", "a #x"]

  @random String.to_integer(System.get_env("ENGRAM_FM_CASES", "3000")) * 5

  test "every short text reads back as itself" do
    assert broken(texts(@hostile, 2) ++ texts(@structure, 4)) == []
  end

  test "generated longer texts read back as themselves" do
    :rand.seed(:exsss, {3140, 3165, 1})
    pieces = @hostile ++ @structure ++ @words ++ ["\n", "\n  ", "\r\n"]

    texts =
      for _ <- 1..@random, do: Enum.map_join(1..:rand.uniform(7), fn _ -> Enum.random(pieces) end)

    assert broken(texts ++ @words) == []
  end

  defp texts(alphabet, max) do
    1..max
    |> Enum.scan([""], fn _, shorter -> for s <- shorter, c <- alphabet, do: s <> c end)
    |> Enum.concat()
  end

  # {text, place, block} for each text a reader does not get back, ten at most.
  defp broken(texts) do
    texts
    |> Enum.uniq()
    |> Enum.chunk_every(50)
    |> Task.async_stream(&broken_in/1, timeout: :infinity)
    |> Stream.flat_map(fn {:ok, bad} -> bad end)
    |> Enum.take(10)
  end

  # One block for the whole chunk (yamerl costs more per call than per line);
  # only a chunk that does not read back is split into its texts.
  defp broken_in(texts) do
    for {place, build} <- places(),
        not reads_back?(build.(texts)),
        text <- texts,
        doc = build.([text]),
        not reads_back?(doc),
        do: {text, place, emit(doc)}
  end

  defp places do
    [
      value: fn texts -> texts |> Enum.with_index(fn t, i -> {"k#{i}", t} end) end,
      key: fn texts -> Enum.map(texts, &{&1, "v"}) end,
      item: fn texts -> [{"k", texts}] end,
      nested: fn texts -> [{"k", [%{"n" => Map.new(texts, &{&1, &1})}]}] end
    ]
  end

  defp emit(doc) do
    Frontmatter.emit(
      Enum.map(doc, &elem(&1, 0)),
      Map.new(doc, fn {k, v} -> {k, Jason.encode!(v)} end)
    )
  end

  # A key after the texts, so one that swallows the next line is seen.
  defp reads_back?(doc) do
    doc = doc ++ [{"last", "v"}]
    block = emit(doc)
    native = Engram.Native.frontmatter_parse(block)

    read(Frontmatter.parse_for_ingest_yaml(block)) == doc and
      (native == nil or Enum.map(native, fn {k, v} -> {k, Jason.decode!(v)} end) == doc)
  end

  defp read({:ok, order, values, raws}) when raws == %{},
    do: Enum.map(order, &{&1, Jason.decode!(values[&1])})

  defp read(other), do: other
end
