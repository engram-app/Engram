defmodule Engram.Parsers.Markdown do
  @moduledoc """
  Heading-aware markdown chunker.

  Splits content at heading boundaries, builds title and heading context
  prefixes, and splits large sections at content-defined paragraph, line, sentence or
  word boundaries (`sizes/1`: 2048 bytes, about 512 tokens, or doubled).
  The chunking runs in Rust: native/engram_native/src/chunker.rs.
  """

  alias Engram.Notes.Frontmatter
  alias Engram.Notes.Helpers
  alias Engram.Notes.KeyAliases
  alias Engram.Notes.LineEndings
  alias Engram.Notes.OkfFields
  alias Engram.ServiceConfig

  # #1620 — bump when a change alters the chunks `parse/2` emits for input it
  # already handled: a different split point, different chunk text, different
  # ordering. Do NOT bump for a change that cannot move a boundary (a typespec,
  # a comment, a refactor with identical output). Every bump costs one re-embed
  # pass over the corpus.
  #
  # 2 — base64 blobs are stripped from section text (`strip_blobs/1`).
  # 3 — CommonMark headings (none inside code; setext counts), only the first
  #     H1 is the title, heading-only and blank chunks dropped, whitespace
  #     normalised, content-anchored splits (#1594), `embed_text` (#1621).
  # 4: wrapped base64 and hex blobs stripped, and a per-chunk `kind`: a
  #     frontmatter chunk is keyword-only, so it no longer holds a dense vector.
  #     Never stamped: held at 3 so prod rebuilds once, at 5.
  # 5: the bundled one-time v5 rebuild (chunker v5 plan, PR-17): everything
  #     in 4, plus a run with no space cut between words (`word_split` in
  #     Rust) and the lead line read under any casing or localized key
  #     (`KeyAliases`). The bump alone rebuilds nothing: until
  #     `INDEX_REBUILD=on`, `Engram.Rebuild.target_versions/0` stays at the
  #     pins (3), so no note is version-stale.
  # 6: the same chunker at doubled sizes (`sizes/1`), built only while
  #     `:chunk_2x` is on. A setting, not a bump: prod runs with
  #     `INDEX_REBUILD=on`, so a build that said 6 by itself would start a
  #     paid pass on deploy.
  @chunker_version 5
  @chunker_2x 6

  # Bytes: {most per chunk, merge below, cut window, runt}. The one source of
  # the sizes; Rust takes them as an argument (`chunker::Sizes`).
  @sizes_1x {2_048, 512, 1_024, 512}
  @sizes_2x {4_096, 1_024, 2_048, 1_024}

  @data_exts [".canvas", ".base"]

  @doc "Whether `path` is a structured file (JSON canvas, Obsidian base), not a markdown note."
  @spec data_file?(String.t()) :: boolean()
  def data_file?(path), do: Path.extname(path) in @data_exts

  @doc """
  Version of the chunking algorithm in this build (#1620).

  Not read directly as a stamp or a staleness target: `EmbedNote` stamps and
  every version check compares `Engram.Rebuild.target_versions/0`, which is
  this build's version only while `INDEX_REBUILD=on` and the pins otherwise.
  A note below the target, or NULL (indexed before the stamp existed), is
  rebuilt rather than skipped, which is how a chunker fix reaches notes
  nobody edits.
  """
  # No @spec: the success typing is exactly these two integers, and dialyzer
  # rejects any wider contract as a supertype.
  def chunker_version,
    do: if(two_x?(), do: @chunker_2x, else: @chunker_version)

  @doc "Whether this build cuts the doubled chunk sizes (`:chunk_2x`)."
  @spec two_x?() :: boolean()
  def two_x?, do: ServiceConfig.get(:chunk_2x, false) == true

  @doc "The chunk sizes of a chunker version (nil: before the stamp existed)."
  # No @spec, as `chunker_version/0`.
  def sizes(version) when is_integer(version) and version >= @chunker_2x, do: @sizes_2x
  def sizes(_version), do: @sizes_1x

  @doc "Most bytes of `text` one chunk of this build holds."
  def max_chunk, do: max_chunk(chunker_version())

  @doc """
  Most bytes of `text` one chunk cut at `version` holds. For stored chunks
  give their note's own stamp: `:chunk_2x` can be off while notes hold v6 ones.
  """
  def max_chunk(version), do: version |> sizes() |> elem(0)

  @doc """
  Parse markdown content into indexable chunks.

  Returns a list of chunk maps:
  - `:position`     — sequential index (0-based)
  - `:text`         — raw chunk text (no context prefix)
  - `:context_text` — "title > heading\\n\\ntext" for keyword search
  - `:embed_text`   — the same, for dense embedding. They are equal for
                      prose; a property note's dense input is its values
  - `:heading_path` — e.g. "Title > H1 > H2" (`:headings` joined, an
                      empty title left out)
  - `:headings`     — the same path as a list, title first ("" for none):
                      a heading may itself contain " > " (chunker v5). A
                      merged chunk's path is the one all its sections share.
  - `:section_count` — how many sections the chunk joins (min512); 1 when
                      it is one section, or part of one
  - `:char_start`   — byte offset in post-frontmatter body
  - `:char_end`     — byte offset end
  - `:kind`:         "prose" | "data" | "frontmatter" | "drawing" |
                      "frontmatter_dense" | "canvas_dense"; only the
                      `dense_kind?/1` ones get a dense vector, the rest are
                      keyword-only

  A `.canvas` or `.base` note has no `"prose"` chunks: they are all `"data"`,
  except that a canvas's text cards (at most 2 KB) are the dense input of its
  first chunk, `"canvas_dense"`. A note of properties alone has one
  `"frontmatter_dense"` chunk: its dense input is the title and the values.
  An Excalidraw note (frontmatter `excalidraw-plugin`) loses its drawing JSON.

  The inputs are the note's bytes only (R3c): no folder, and the title is
  the frontmatter `title:` or the first H1, never the file name, so a rename
  or a move leaves every chunk, and every reuse fingerprint, as it was. The
  prefix is the title and the headings ("" and the headings alone without
  a title); aliases join the lead line of the first dense chunk. `legacy:
  true` builds the pre-R3c inputs byte for byte (the folder, the file-name
  title, aliases in every prefix), for the reuse fingerprints of points
  indexed before it (`Engram.Indexing`). Contract: deleted with that
  candidate.

  `frontmatter:` the caller's `FlatFields.frontmatter/1` of `content`,
  reused instead of splitting and parsing the block again (parse once).

  `chunker:` the chunker version whose sizes to cut at (`sizes/1`), 5 when
  not given. An index pass gives the version it stamps; a reader of stored
  points gives the note's own stamp, or its chunks match no row.

  Exception: when frontmatter is present, a synthetic chunk carrying the raw
  frontmatter block is appended last, with `heading_path` fixed to
  `"frontmatter"`, `kind` `"frontmatter"` and `char_start`/`char_end` both
  fixed to `0`.
  """
  def parse(content, path, opts \\ [])

  def parse("", _path, _opts), do: []

  def parse(raw, path, opts) do
    # The frontmatter codec and the heading patterns all expect LF, so a CRLF
    # note lost its frontmatter chunk and had its body cut short (#1605).
    # Invalid UTF-8 is scrubbed: the Rust side takes only valid text.
    # A leading BOM is dropped here only, so a BOM note's frontmatter
    # chunks as frontmatter; the shared splitter (CRDT ingest) keeps it.
    content =
      raw
      |> Helpers.scrub_utf8()
      |> LineEndings.to_lf()
      |> String.replace_prefix("\uFEFF", "")

    legacy? = Keyword.get(opts, :legacy, false)
    folder = if legacy?, do: Helpers.extract_folder(path), else: ""
    # `Helpers.extract_title/2`'s file-name fallback (pre-R3c), else none.
    fallback = if legacy?, do: Helpers.title_fallback(path), else: ""

    # Structured files (JSON canvas, Obsidian bases) are keyword-only whole.
    data? = data_file?(path)

    fm = frontmatter(content, given_frontmatter(raw, content, opts))

    # Parse once: the chunk call reads the title (`note_title/1`) off its
    # own heading parse. Only aliases need it first, to drop the one that
    # repeats it, and few notes have any.
    {title, aliases} =
      case alias_values(fm) do
        [] ->
          {{:derive, fallback}, []}

        values ->
          title = Engram.Native.note_title(content) || fallback
          {title, dedup_aliases(values, title)}
      end

    content
    |> Engram.Native.chunk(
      folder,
      title,
      aliases,
      lead(fm),
      {legacy?, sizes(opts[:chunker])}
    )
    |> canvas_cards(path, content)
    |> Enum.with_index(fn {text, context_text, embed_text, {headings, members}, char_start,
                           char_end, kind},
                          position ->
      %{
        position: position,
        text: text,
        context_text: context_text,
        embed_text: embed_text,
        heading_path: heading_path(headings),
        headings: headings,
        section_count: members,
        char_start: char_start,
        char_end: char_end,
        kind: if(data? and kind == "prose", do: "data", else: kind)
      }
    end)
  end

  defp heading_path(["" | headings]), do: Enum.join(headings, " > ")
  defp heading_path(headings), do: Enum.join(headings, " > ")

  @doc "Whether chunks of `kind` get a dense vector."
  @spec dense_kind?(String.t()) :: boolean()
  def dense_kind?(kind), do: kind in ~w(prose frontmatter_dense canvas_dense)

  @max_cards 2_048
  # ponytail: a canvas over this keeps its cards keyword-only rather than
  # decode the whole JSON on the embed worker (review L5).
  @max_canvas_decode 1_048_576

  # F12: the cards are a canvas's prose. The point count does not change:
  # the first chunk carries them as its dense input.
  defp canvas_cards([{text, ctx, embed, hs, s, e, _kind} | rest] = chunks, path, content) do
    with ".canvas" <- Path.extname(path),
         true <- byte_size(content) <= @max_canvas_decode,
         {:ok, %{"nodes" => nodes}} when is_list(nodes) <- Engram.Json.decode(content),
         cards when cards != "" <- card_text(nodes) do
      # The prefix and its "\n\n", or "" (no title, R3c).
      prefix = binary_part(embed, 0, byte_size(embed) - byte_size(text))
      [{text, ctx, prefix <> cards, hs, s, e, "canvas_dense"} | rest]
    else
      _ -> chunks
    end
  end

  defp canvas_cards([], _path, _content), do: []

  defp card_text(nodes) do
    nodes
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => t} when is_binary(t) -> [t |> strip_blobs() |> String.trim()]
      _ -> []
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> cut_bytes(@max_cards)
  end

  # A pasted image or attachment in a card is base64, not meaning (review
  # L6): a run of 100+ base64 chars with both cases and digits goes, as the
  # chunker's `strip_blobs` does for note text.
  defp strip_blobs(t) do
    Regex.replace(~r/(?:data:[\w\/+.-]+;base64,)?[A-Za-z0-9+\/=_-]{100,}/, t, fn run ->
      if run =~ ~r/[A-Z]/ and run =~ ~r/[a-z]/ and run =~ ~r/[0-9]/, do: "", else: run
    end)
  end

  # The longest valid UTF-8 prefix of at most `max` bytes.
  defp cut_bytes(s, max) when byte_size(s) <= max, do: s
  defp cut_bytes(s, max), do: s |> binary_part(0, max) |> String.chunk(:valid) |> hd()

  # The decoded top-level frontmatter values, named fields under their
  # English key (`OkfFields.values/1`: `説明` is `description`); %{} when
  # there is none or it is not YAML.
  # Only the keys the prefix and lead read; a block naming none of them is
  # not parsed at all (review L5: YamlElixir on every embed pass).
  defp frontmatter(content, given) do
    with {block, parsed} when is_binary(block) <-
           if(is_nil(given), do: split(content), else: given),
         true <- String.contains?(block, ["alias" | KeyAliases.markers("description")]) do
      (parsed || Frontmatter.parse(block)) |> OkfFields.values()
    else
      _ -> %{}
    end
  end

  defp split(content) do
    case Frontmatter.split(content) do
      {block, _body} when is_binary(block) -> {block, nil}
      _ -> nil
    end
  end

  # The caller's `FlatFields.frontmatter/1` of the raw note (`:frontmatter`,
  # `Engram.Indexing`): one split and YAML parse serve the filter fields and
  # the chunk lead. Only when normalising left the note as it was (valid
  # UTF-8, no CR, no BOM: almost every note); else the split above runs on
  # the normalised text, as before. `false`: no frontmatter.
  defp given_frontmatter(raw, content, opts) do
    case Keyword.fetch(opts, :frontmatter) do
      {:ok, fm} when raw == content -> fm || false
      _ -> nil
    end
  end

  @doc """
  The note's aliases for the first chunk's lead line: `aliases` (a list or
  one scalar) then the legacy `alias`, strings and numbers only, trimmed,
  empty ones dropped, deduplicated case-insensitively against each other
  and the title. The chunker joins them and caps the part at 200 chars.
  """
  @spec aliases(map(), String.t()) :: [String.t()]
  def aliases(values, title), do: values |> alias_values() |> dedup_aliases(title)

  # `aliases/2` before the title is known: [] means no title is needed.
  defp alias_values(values) do
    ["aliases", "alias"]
    |> Enum.flat_map(&List.wrap(values[&1]))
    |> Enum.flat_map(fn
      v when is_binary(v) -> [one_line(v)]
      v when is_number(v) -> [to_string(v)]
      _ -> []
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp dedup_aliases(values, title) do
    values
    |> Enum.uniq_by(&Engram.Casefold.downcase/1)
    |> Enum.reject(&(Engram.Casefold.downcase(&1) == Engram.Casefold.downcase(title)))
  end

  @max_lead 200
  # A type is a word or two; a pasted one must not grow a paid input (M6).
  @max_type 64

  @doc """
  The line after the first chunk's prefix: `"Type: description"`, or the
  description alone; nil without a description (a `type` alone adds
  nothing). The description is one line, cut at 200 B. Note content: never
  log it.
  """
  @spec lead(map()) :: String.t() | nil
  def lead(values) do
    with d when is_binary(d) <- values["description"],
         d when d != "" <- d |> one_line() |> cut_bytes(@max_lead) do
      case values["type"] do
        t when is_binary(t) and t != "" -> cut_bytes(one_line(t), @max_type) <> ": " <> d
        _ -> d
      end
    else
      _ -> nil
    end
  end

  defp one_line(s), do: s |> String.split() |> Enum.join(" ")
end
