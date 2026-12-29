defmodule Engram.Links.PropertyLinks do
  @moduledoc """
  The links in a note's properties (Engram#3231), as Obsidian reads them: a
  text value that is one link and nothing else, `[[Note]]` or `[label](Note.md)`,
  on its own, in a list, or nested deeper. An embed, or a link with words
  around it, is plain text there, and so is a property name.

  Read from the properties as the CRDT doc holds them (each value a JSON
  string), so extraction and the rename rewrite see the same links. The body's
  own parser reads them, all in one call. A property kept as its raw source
  (YAML that could not be read) has none.

  A link's `target_start` and `position` are its place in the order of the
  note's property links, counted up to -1, not an offset. So they are unique,
  sort before the body's links, and `position < 0` tells the two apart, on a
  stored row too: a rename counts the copies of each place alone. The `:field`
  says where the link really is.
  """

  alias Engram.Links.{Parser, Rewriter}
  alias Engram.Notes.Frontmatter

  @typedoc "Order, JSON values and raw spans, as `Frontmatter.parse_for_ingest/1` gives them."
  @type properties :: {[String.t()], %{String.t() => term()}, %{String.t() => String.t()}}

  # Between two values in the one text the parser gets. The blank lines end
  # what a value left open for the Markdown parser (a code mark), and `((` ends
  # a link target that never closes: neither reaches the next value.
  @apart "\n\n((\n\n"

  @doc """
  The links in the properties of the note text `text`, capped. `read` parses
  the YAML block; its `:slow` is handed back (`Frontmatter.parse_fast/1`).
  """
  @spec of_text(String.t(), (String.t() -> term())) :: [map()] | :slow
  def of_text(text, read \\ &Frontmatter.parse_for_ingest/1) do
    with block when is_binary(block) <- linking_block(text),
         {:ok, order, values, raws} <- read.(block) do
      # YAML aliases can repeat a list far past its own size.
      {order, values, raws}
      |> found(&Parser.extract/1)
      |> Enum.map(&elem(&1, 0))
      |> Parser.cap()
      |> numbered()
    else
      :slow -> :slow
      _ -> []
    end
  end

  @doc "Every link of `properties`, uncapped, each with the `:field` it was found in."
  @spec occurrences(properties()) :: [map()]
  def occurrences(properties) do
    properties
    |> found(&Parser.extract_all/1)
    |> Enum.map(fn {link, field} -> Map.put(link, :field, field) end)
    |> numbered()
  end

  @doc "Whether a link or a stored row is a property's, not of a body or a canvas."
  @spec property?(%{position: integer()}) :: boolean()
  def property?(%{position: position}), do: position < 0

  @doc """
  `{key, json}` for each property `edits` change (the rewriter's edits, with
  the `:field` of `occurrences/1`). Only the changed texts are written anew: the
  rest of the value keeps its bytes.
  """
  @spec splice([map()]) :: [{String.t(), String.t()}]
  def splice(edits) do
    # Grouped by key alone: a key has one value, which may be large.
    for {key, of_key} <- Enum.group_by(edits, &elem(&1.field, 0)) do
      json = elem(hd(of_key).field, 1)

      texts =
        for %{field: {_, _, {at, len}, text, start}} = edit <- of_key do
          new = Rewriter.splice(text, [%{edit | rel_start: start}])
          %{rel_start: at, len: len, new: Engram.Json.encode!(new)}
        end

      {key, Rewriter.splice(json, texts)}
    end
  end

  # The properties' source, when it may hold a link: nearly all do not, and then
  # nothing is parsed.
  defp linking_block(text) do
    case Frontmatter.split(text) do
      {block, _body} when is_binary(block) -> if may_link?(block), do: block
      _ -> nil
    end
  end

  defp may_link?(source), do: :binary.match(source, ["[[", "]("]) != :nomatch

  # `{link, field}` of each link in order. A value repeated by a YAML
  # alias is searched once, and each distinct text parsed once (`parse`).
  defp found({order, values, raws}, parse) do
    linking =
      for key <- Frontmatter.unique_order(order),
          not is_map_key(raws, key),
          json = Map.get(values, key),
          is_binary(json) and may_link?(json),
          do: {key, json}

    texts = linking |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.map(&{&1, texts(&1)})

    links =
      for({json, spans} <- texts, {at, len} <- spans, do: binary_part(json, at, len))
      |> Enum.uniq()
      |> whole_links(parse)

    spans = Map.new(texts)

    for {key, json} <- linking,
        {at, len} = span <- Map.fetch!(spans, json),
        {link, text} <- List.wrap(links[binary_part(json, at, len)]),
        do: {link, {key, json, span, text, link.target_start}}
  end

  defp numbered(links) do
    links
    |> Enum.with_index(-length(links))
    |> Enum.map(fn {link, n} -> %{link | target_start: n, position: n} end)
  end

  # `{start, length}` of each string value in `json` that opens as a link does.
  # A string followed by a colon (the group) is a name. Possessive, so one pass
  # whatever the value.
  defp texts(json) do
    for [{at, len}] <- Regex.scan(~r/"(?:[^"\\]++|\\.)*+"(\s*+:)?/s, json, return: :index),
        binary_part(json, at + 1, 1) == "[",
        do: {at, len}
  end

  # `%{string => {link, text}}` for each of the JSON `strings` that is one link
  # and nothing else.
  defp whole_links(strings, parse) do
    # Compiled once: built per string they cost more than the parse.
    escape = :binary.compile_pattern("\\")
    brackets = :binary.compile_pattern(["[[", "]]"])
    paren = :binary.compile_pattern(")")

    texts =
      for string <- strings,
          {:ok, text} <- [decoded(string, :binary.match(string, escape) != :nomatch)],
          do: {string, text}

    {placed, _end} =
      Enum.map_reduce(texts, 0, fn {string, text}, at ->
        {{string, text, at}, at + byte_size(text) + byte_size(@apart)}
      end)

    by_start = texts |> parsed(parse) |> Map.new(&{&1.position, &1})

    for {string, text, at} <- placed,
        %{link_type: "wikilink"} = link <- List.wrap(by_start[at]),
        link = %{link | target_start: link.target_start - at},
        whole?(text, link, if(link.form == :wiki, do: brackets, else: paren)),
        into: %{},
        do: {string, {link, text}}
  end

  defp parsed([], _parse), do: []
  defp parsed(texts, parse), do: texts |> Enum.map_join(@apart, &elem(&1, 1)) |> parse.()

  # A name has no line break, which in the shared text could open a block of
  # its own. In JSON one is always escaped.
  defp decoded(string, true) do
    with {:ok, text} <- Engram.Json.decode(string),
         do: if(String.contains?(text, ["\n", "\r"]), do: :error, else: {:ok, text})
  end

  defp decoded(string, false), do: {:ok, binary_part(string, 1, byte_size(string) - 2)}

  # Whether `link`, which starts `text`, also ends it.
  defp whole?("[[" <> rest, %{form: :wiki}, brackets) do
    size = byte_size(rest) - 2
    :binary.match(rest, brackets) == {size, 2}
  end

  # What follows the target (an anchor, a title) holds no `)` but the last.
  defp whole?("[" <> _ = text, %{form: :markdown, target_start: at, target_len: len}, paren) do
    rest = binary_part(text, at + len, byte_size(text) - at - len)
    :binary.match(rest, paren) == {byte_size(rest) - 1, 1}
  end

  defp whole?(_text, _link, _end), do: false
end
