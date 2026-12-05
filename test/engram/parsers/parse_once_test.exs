defmodule Engram.Parsers.ParseOnceTest do
  # Parse once: `Markdown.parse/3` no longer calls `note_title` before the
  # chunk call (the chunker reads the title off its own heading parse), and
  # reuses the caller's frontmatter parse. Its output must stay byte for byte
  # what the old composition gave: chunk text and prefixes feed the reuse
  # fingerprints, and any drift re-embeds notes nobody edited.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Engram.Notes.{FlatFields, Frontmatter, Helpers, KeyAliases, LineEndings, OkfFields}
  alias Engram.Parsers.Markdown

  @golden "test/support/fixtures/chunker_golden.json.gz"
  @external_resource @golden
  @notes @golden |> File.read!() |> :zlib.gunzip() |> Jason.decode!() |> Enum.map(& &1["input"])

  # The composition before parse once, verbatim (`.md` paths: no canvas
  # cards, no data kind): the title in its own `note_title` call.
  defp before(raw, path, legacy?) do
    content =
      raw |> Helpers.scrub_utf8() |> LineEndings.to_lf() |> String.replace_prefix("﻿", "")

    {folder, title} =
      if legacy?,
        do: {Helpers.extract_folder(path), Helpers.extract_title(content, path)},
        else: {"", Engram.Native.note_title(content) || ""}

    fm =
      with {block, _} when is_binary(block) <- Frontmatter.split(content),
           true <- String.contains?(block, ["alias" | KeyAliases.markers("description")]) do
        block |> Frontmatter.parse() |> OkfFields.values()
      else
        _ -> %{}
      end

    content
    |> Engram.Native.chunk(folder, title, Markdown.aliases(fm, title), Markdown.lead(fm), legacy?)
    |> Enum.with_index(fn {text, ctx, emb, {hs, members}, s, e, kind}, position ->
      %{
        position: position,
        text: text,
        context_text: ctx,
        embed_text: emb,
        heading_path: heading_path(hs),
        headings: hs,
        section_count: members,
        char_start: s,
        char_end: e,
        kind: kind
      }
    end)
  end

  defp heading_path(["" | hs]), do: Enum.join(hs, " > ")
  defp heading_path(hs), do: Enum.join(hs, " > ")

  defp assert_same(raw, path \\ "dir/Some Note.md") do
    for legacy? <- [false, true] do
      want = before(raw, path, legacy?)
      assert Markdown.parse(raw, path, legacy: legacy?) == want, inspect({raw, legacy?})

      # The caller's frontmatter parse (`Indexing.prepare_index/4`) changes
      # nothing either, whether or not normalising touched the note.
      given = FlatFields.frontmatter(raw)

      assert Markdown.parse(raw, path, legacy: legacy?, frontmatter: given) == want,
             inspect({raw, legacy?, :given})
    end
  end

  # The reference is the old code: on main it gives the golden output.
  test "the reference is the golden output" do
    for raw <- Enum.take(@notes, 200),
        do: assert(before(raw, "x.md", false) == Markdown.parse(raw, "x.md"))
  end

  test "the golden notes chunk as before" do
    Enum.each(@notes, &assert_same/1)
  end

  test "notes whose title needs the old order: aliases, BOMs, CRLF, bad bytes" do
    notes = [
      "---\naliases: [Some Note, Other]\n---\n# Some Note\n\nbody",
      "---\naliases: [x]\n---\n\n```\n# not a title\n```\n# Real\n",
      "---\nalias: Solo\ndescription: d\ntype: T\n---\n# Solo\n",
      "---\ntitle: From fm\naliases: [from fm]\n---\n# H1\n",
      "---\r\ntitle: Windows\r\naliases: [w]\r\n---\r\n# H\r\nbody\r\n",
      "﻿---\ndescription: bom\n---\n# H\n\ntext\n",
      "﻿﻿# two BOMs\n\n```\n# c\n```\n",
      "# Bad \xFF bytes\n\n---\naliases: [y]\n---\n",
      "---\naliases: [y]\n---\n# Bad \xFE\n",
      "---\nexcalidraw-plugin: parsed\n---\n# Drawing\n```json\n{}\n```\n",
      "no heading, no frontmatter",
      "```sh\n# only in code\n```\n"
    ]

    Enum.each(notes, &assert_same/1)
    assert_same("# Untitled?\n", "Folder/File Name.md")
    assert_same("plain", "Folder/File Name.md")
  end

  defp nif_calls(fun) do
    ref = Engram.NativeScheduled.attach_nif_events()
    fun.()
    collect(ref, [])
  end

  defp collect(ref, acc) do
    receive do
      {[:engram, :nif, :call, :stop], ^ref, _, %{nif: nif}} -> collect(ref, [nif | acc])
    after
      0 -> Enum.frequencies(acc)
    end
  end

  # Fails before parse once: `note_title` ran in a call of its own, and the
  # frontmatter was split and parsed again after the caller had. The one
  # `utf8_scrub` is the parse's boundary validity check.
  test "a note is parsed by one chunk call, its frontmatter once" do
    raw = "---\ndescription: about\ntags: [a]\n---\n# Title\n\n```sh\n# c\n```\n\nbody"

    calls =
      nif_calls(fn ->
        given = FlatFields.frontmatter(raw)
        Markdown.parse(raw, "x.md", frontmatter: given)
      end)

    assert calls == %{chunk: 1, frontmatter_split: 1, frontmatter_parse: 1, utf8_scrub: 1}

    # Aliases are deduplicated against the title, so it is read first.
    with_alias = "---\naliases: [Title]\n---\n# Title\n"
    assert %{note_title: 1, chunk: 1} = nif_calls(fn -> Markdown.parse(with_alias, "x.md") end)
  end

  defp piece do
    member_of([
      "# Title\n",
      "## Sub\n",
      "```\n# in code\n```\n",
      "`# span`",
      "    # indented\n",
      "> # quoted\n",
      "Setext\n===\n",
      "text with #tag and [[link]]\n",
      "\n\n",
      "\r\n",
      "\r",
      "- item\n",
      "﻿",
      <<0xFF>>,
      "---\n"
    ])
  end

  defp frontmatter do
    member_of([
      "",
      "---\ntitle: FM\n---\n",
      "---\naliases: [Title, A]\n---\n",
      "---\nalias: title\ndescription: about\n---\n",
      "---\ndescription: d\ntype: Kind\n---\n",
      "---\r\naliases: [x]\r\n---\r\n",
      "﻿---\ntitle: B\n---\n",
      "---\nexcalidraw-plugin: parsed\n---\n"
    ])
  end

  property "generated notes chunk as before" do
    check all(
            fm <- frontmatter(),
            parts <- list_of(piece(), max_length: 30),
            max_runs: 300
          ) do
      assert_same(fm <> Enum.join(parts))
    end
  end
end
