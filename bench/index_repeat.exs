# Repeated CPU work on the index path, before and after, per note.
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/index_repeat.exs
#
# 1. Vector cache digests: every dense text of a pass, under the pass model
#    and one higher-tier model (a Free pass: lite, then large). Before: the
#    Elixir digest per model (NFC + `\p{Cf}` strip + SHA-256 each time).
#    After: one batched NIF call, each text normalized once.
# 2. The legacy twin parse of an edit (`Markdown.parse/3` `legacy: true`):
#    before, most edits paid it; after, only notes whose leftover rows were
#    built from an unmatched chunk's text. The after cost is the gate: one
#    `text_sum/2` per unmatched chunk.
# 3. UTF-8 validity: decrypt, `Markdown.parse/3`, `extract_title_and_tags/2`
#    and `Links.Parser` each checked the note (`String.valid?`, 4 passes).
#    After: decrypt, parse and links check it in Rust (`utf8_scrub`), and
#    `note_meta` scrubs inside its own call (no pass of its own).
#
# Best of 5 rounds; per-note mean over the set.
alias Engram.Indexing
alias Engram.Indexing.VectorCache
alias Engram.Parsers.Markdown

golden =
  "test/support/fixtures/chunker_golden.json.gz"
  |> File.read!()
  |> :zlib.gunzip()
  |> Jason.decode!()
  |> Enum.map(& &1["input"])

section = fn i ->
  "## Section #{i}\n\nParagraph #{i} about the vault and search, café naïve résumé, " <>
    "a [[link #{i}]] and #tag. " <>
    String.duplicate("More words in the paragraph. ", 20) <> "\n\n"
end

note = fn n, salt -> "# Note #{salt}\n\n" <> Enum.map_join(1..n, &section.(&1 + salt)) end

sets = [
  {"golden set, 809 notes", golden},
  {"prose 8 KB x 100", for(i <- 1..100, do: note.(12, i))},
  {"prose 200 KB x 5", for(i <- 1..5, do: note.(300, i))}
]

large = [model: "voyage-4-large", dims: 1024, dtype: "float", input_type: "document"]
lite = Keyword.put(large, :model, "voyage-4-lite")
ck = :crypto.strong_rand_bytes(32)

best = fn fun ->
  for(_ <- 1..5, do: fun |> :timer.tc() |> elem(0)) |> Enum.min()
end

us = fn total, n -> :erlang.float_to_binary(total / n, decimals: 1) end

# The Elixir scrub before it moved to Rust (origin/main e5e5e3d28).
old_valid = fn s -> String.valid?(s) end

IO.puts("| Set | Item | Before (us/note) | After (us/note) |")
IO.puts("|---|---|---|---|")

for {name, notes} <- sets do
  n = length(notes)
  parsed = Enum.map(notes, &Markdown.parse(&1, "Folder/Note.md"))
  texts = Enum.map(parsed, fn chunks -> Enum.map(chunks, & &1.embed_text) end)

  before1 =
    best.(fn ->
      for ts <- texts, t <- ts, do: [VectorCache.digest(t, lite), VectorCache.digest(t, large)]
    end)

  after1 = best.(fn -> for ts <- texts, do: VectorCache.digests_many(ts, [lite, large]) end)
  IO.puts("| #{name} | 1. cache digests, 2 models | #{us.(before1, n)} | #{us.(after1, n)} |")

  before2 = best.(fn -> for t <- notes, do: Markdown.parse(t, "Folder/Note.md", legacy: true) end)
  # The gate: one checksum per unmatched chunk (a one-chunk edit: one).
  after2 = best.(fn -> for ts <- texts, do: Indexing.text_sum(ck, hd(ts ++ [""])) end)
  IO.puts("| #{name} | 2. legacy twin parse per edit | #{us.(before2, n)} | #{us.(after2, n)} |")

  before3 = best.(fn -> for t <- notes, _ <- 1..4, do: old_valid.(t) end)
  after3 = best.(fn -> for t <- notes, _ <- 1..3, do: Engram.Native.utf8_scrub(t) end)
  IO.puts("| #{name} | 3. UTF-8 checks per pass | #{us.(before3, n)} | #{us.(after3, n)} |")
end
