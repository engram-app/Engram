# Parse once, end to end: what `Engram.Indexing.prepare_index/4` spends
# turning a note into chunks, before and after.
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/parse_once.exs
#
# Before: `Native.note_title` (a pulldown-cmark parse of its own), the
# frontmatter split and YAML parse inside `Markdown.parse/3`, the chunk call,
# then `FlatFields.frontmatter/1` splitting and parsing the frontmatter again.
# After: one `FlatFields.frontmatter/1`, then `Markdown.parse/3` reusing it,
# its chunk call deriving the title from its own heading parse. Both build
# the same chunk maps.
#
# The NIF is built in the profile of the MIX_ENV (debug outside prod), so
# read the ratio, not the absolute time; the Rust-only release numbers are
# `parse_once_bench` in CI's Rust step.
alias Engram.Notes.{FlatFields, Frontmatter, Helpers, KeyAliases, LineEndings, OkfFields}
alias Engram.Parsers.Markdown

golden =
  "test/support/fixtures/chunker_golden.json.gz"
  |> File.read!()
  |> :zlib.gunzip()
  |> Jason.decode!()
  |> Enum.map(& &1["input"])

section = fn i ->
  "## Section #{i}\n\nParagraph #{i} about the vault and search, a [[link #{i}]] and #tag.\n\n" <>
    "```sh\n# step #{i}\nmake run\n```\n\n- item #{i}\n- item `#{i}`\n\n"
end

note = fn head, n, salt -> head <> Enum.map_join(0..(n - 1), &section.(&1 + salt)) end

shapes = [
  {"golden set, 809 notes", golden},
  {"h1 + description, 4 KB x 250",
   for(i <- 1..250, do: note.("---\ndescription: d#{i}\ntags: [a]\n---\n# Note #{i}\n\n", 16, i))},
  {"no h1, 16 KB x 64", for(i <- 1..64, do: note.("", 64, i))},
  {"h1, 1 MB x 3", for(i <- 1..3, do: note.("# Big\n\n", 6_000, i))}
]

before = fn raw ->
  content =
    raw |> Helpers.scrub_utf8() |> LineEndings.to_lf() |> String.replace_prefix("﻿", "")

  title = Engram.Native.note_title(content) || ""

  fm =
    with {block, _} when is_binary(block) <- Frontmatter.split(content),
         true <- String.contains?(block, ["alias" | KeyAliases.markers("description")]) do
      block |> Frontmatter.parse() |> OkfFields.values()
    else
      _ -> %{}
    end

  content
  |> Engram.Native.chunk(
    "",
    title,
    Markdown.aliases(fm, title),
    Markdown.lead(fm),
    {false, Markdown.sizes(5)}
  )
  |> Enum.with_index(fn {text, ctx, emb, {hs, n}, s, e, kind}, i ->
    %{position: i, text: text, context_text: ctx, embed_text: emb, headings: hs}
    |> Map.merge(%{heading_path: Enum.join(hs, " > "), section_count: n})
    |> Map.merge(%{char_start: s, char_end: e, kind: kind})
  end)

  FlatFields.frontmatter(raw)
end

after_ = fn raw ->
  given = FlatFields.frontmatter(raw)
  Markdown.parse(raw, "x.md", frontmatter: given)
end

# Interleaved, a GC before each run, so neither side pays the other's garbage.
best = fn notes, fs ->
  1..5
  |> Enum.map(fn _ ->
    Enum.map(fs, fn f ->
      :erlang.garbage_collect()
      {us, _} = :timer.tc(fn -> Enum.each(notes, f) end)
      us
    end)
  end)
  |> Enum.zip_with(&Enum.min/1)
end

for {shape, notes} <- shapes do
  mb = notes |> Enum.map(&byte_size/1) |> Enum.sum() |> Kernel./(1_000_000)
  [b, a] = best.(notes, [before, after_])

  IO.puts(
    :io_lib.format("~-32s ~6.2f MB  before ~8.1f ms  after ~8.1f ms  ~5.1f% less", [
      shape,
      mb,
      b / 1000,
      a / 1000,
      100 * (1 - a / b)
    ])
  )
end
