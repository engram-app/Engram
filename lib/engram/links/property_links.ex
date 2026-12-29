defmodule Engram.Links.PropertyLinks do
  @moduledoc """
  The links in a note's properties (Engram#3231), as Obsidian reads them: a
  text value that is one link and nothing else, `[[Note]]` or `[label](Note.md)`,
  on its own, in a list, or nested deeper. An embed, or a link with words
  around it, is plain text there, and so is a property name.

  Read from the properties as the CRDT doc holds them (each value a JSON
  string), so extraction and the rename rewrite see the same links. Each link
  is parsed by the body's own parser. A property kept as its raw source (YAML
  that could not be read) has none.

  A link's `target_start` and `position` are its place in the order of all
  property links (0, 1, ...), not an offset: they are unique, and below every
  link of the body. The `:field` says where it really is.
  """

  alias Engram.Links.{Parser, Rewriter}
  alias Engram.Notes.Frontmatter

  @typedoc "Order, JSON values and raw spans, as `Frontmatter.parse_for_ingest/1` gives them."
  @type properties :: {[String.t()], %{String.t() => term()}, %{String.t() => String.t()}}

  @doc "The links in the properties of the note text `text`."
  @spec of_text(String.t()) :: [map()]
  def of_text(text) do
    with block when is_binary(block) <- linking_block(text),
         {:ok, order, values, raws} <- Frontmatter.parse_for_ingest(block) do
      # YAML aliases can repeat a list past its own size: the rest would take
      # the positions of the body's links.
      {order, values, raws}
      |> occurrences()
      |> Enum.take(byte_size(block))
      |> Enum.map(&Map.delete(&1, :field))
    else
      _ -> []
    end
  end

  @doc """
  Whether `of_text/1` needs the slow YAML reader for `text` (milliseconds, not
  microseconds), so a read of many notes can use the stored links instead.
  """
  @spec slow?(String.t()) :: boolean()
  def slow?(text) do
    case linking_block(text) do
      nil -> false
      block -> not Frontmatter.fast?(block)
    end
  end

  @doc "Every link of `properties`, uncapped, each with the `:field` it was found in."
  @spec occurrences(properties()) :: [map()]
  def occurrences({order, values, raws}) do
    found =
      for key <- Frontmatter.unique_order(order),
          not is_map_key(raws, key),
          json = Map.get(values, key),
          is_binary(json) and may_link?(json),
          {at, len} <- texts(json),
          {:ok, text} <- [Engram.Json.decode(binary_part(json, at, len))],
          link = whole_link(text),
          do: {link, {key, json, {at, len}, text}}

    Enum.with_index(found, fn {link, {key, json, span, text}}, n ->
      field = {key, json, span, text, link.target_start}
      Map.merge(link, %{target_start: n, position: n, field: field})
    end)
  end

  @doc "Whether `link` came from `occurrences/1`, not from a body or a canvas."
  @spec property?(map()) :: boolean()
  def property?(link), do: match?(%{field: {_key, _json, _span, _text, _start}}, link)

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

  # `{start, length}` of each string value in `json` that opens as a link does.
  # A string followed by a colon (the group) is a name. Possessive, so one pass
  # whatever the value.
  defp texts(json) do
    for [{at, len}] <- Regex.scan(~r/"(?:[^"\\]++|\\.)*+"(\s*+:)?/s, json, return: :index),
        binary_part(json, at + 1, 1) == "[",
        do: {at, len}
  end

  # The one link `text` is, or nil.
  defp whole_link(text) do
    case Parser.extract_all(text) do
      [%{link_type: "wikilink"} = link] -> if whole?(text, link), do: link
      _ -> nil
    end
  end

  defp whole?("[[" <> rest, %{form: :wiki}) do
    size = byte_size(rest) - 2
    :binary.match(rest, ["[[", "]]"]) == {size, 2}
  end

  # What follows the target (an anchor, a title) holds no `)` but the last.
  defp whole?("[" <> _ = text, %{form: :markdown, target_start: at, target_len: len}) do
    rest = binary_part(text, at + len, byte_size(text) - at - len)
    :binary.match(rest, ")") == {byte_size(rest) - 1, 1}
  end

  defp whole?(_text, _link), do: false
end
