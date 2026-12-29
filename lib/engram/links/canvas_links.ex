defmodule Engram.Links.CanvasLinks do
  @moduledoc """
  The links inside a canvas (Engram#3196), and `extract/2`, the one way to get
  the links of a note of any type (a text note's are those of its properties,
  `PropertyLinks`, then those of its body).

  A board links in two places: the markdown of a text card, read by the same
  parser as a note's body, and the `file` of a file card, which is a full vault
  path (`form: :file`, stored as an embed; its `subpath` is the anchor). Group
  and edge labels are plain text in Obsidian, so nothing in them is a link.

  Accepted: links and backlinks are read by name, so a card whose file is gone
  can show as linked to another file of that name, where Obsidian shows it
  missing. A rename never goes by that (`Rewriter`, `Links.dangling_basenames/4`).

  Every link field gets a range of its own (`base`) on one running offset, so
  `position` is unique over the board (the key of `note_links`) and a planned
  edit maps back to its card. The offsets mean nothing in the stored JSON.
  """

  alias Engram.Links.{Parser, PropertyLinks}
  alias Engram.Notes.{CanvasCodec, CrdtBridge}

  @typedoc "A field that holds links: its card's id, its name, its offset, its text."
  @type field :: {String.t(), String.t(), non_neg_integer(), String.t()}

  @doc "The links to store for a note at `path` whose text is `text`, capped as `Parser.extract/1`."
  @spec extract(String.t(), String.t() | nil) :: [map()]
  def extract(text, path) do
    with :canvas <- CrdtBridge.shape(path),
         {:ok, %{nodes: nodes}} <- CanvasCodec.parse(text) do
      nodes
      |> Enum.map(&{&1["id"], &1})
      |> fields()
      |> Stream.flat_map(&links(&1, :capped))
      |> capped()
    else
      :text -> extract_text(text)
      # A board that is not valid canvas JSON is read as the text it is.
      _ -> Parser.extract(text)
    end
  end

  @doc """
  Every link of `cards` (`{id, node}`), uncapped, for the rename rewrite. Each
  carries the `:field` it was found in.
  """
  @spec occurrences([{String.t(), map()}]) :: [map()]
  def occurrences(cards), do: cards |> fields() |> Enum.flat_map(&links(&1, :all))

  defp extract_text(text) do
    case PropertyLinks.of_text(text) do
      [] -> Parser.extract(text)
      links -> capped(links ++ Parser.extract(text))
    end
  end

  # The first `max_links/0`, then one per new target, as the parser caps one
  # text. A stream for a board: it never holds all its links at once.
  defp capped(links) do
    max = Parser.max_links()

    {kept, _count, _seen, cut?} =
      Enum.reduce(links, {[], 0, MapSet.new(), false}, &keep(&1, &2, max))

    if cut?, do: Parser.report_truncated()
    Enum.reverse(kept)
  end

  defp keep(link, {kept, count, seen, cut?}, max) do
    new? = not MapSet.member?(seen, link.target)

    if count < max or (new? and count < 2 * max),
      do: {[Map.delete(link, :field) | kept], count + 1, MapSet.put(seen, link.target), cut?},
      else: {kept, count, seen, true}
  end

  defp fields(cards) do
    {fields, _end} =
      Enum.flat_map_reduce(cards, 0, fn {id, node}, base ->
        case link_field(node) do
          nil -> {[], base}
          {key, text} -> {[{{id, key, base, text}, node["subpath"]}], base + byte_size(text) + 1}
        end
      end)

    fields
  end

  defp link_field(%{"type" => "text", "text" => text}) when is_binary(text), do: {"text", text}

  defp link_field(%{"type" => "file", "file" => file}) when is_binary(file) and file != "",
    do: {"file", file}

  defp link_field(_node), do: nil

  # Parsed after a newline: a card that opens with `---` is a rule on the card,
  # where a note would open its frontmatter, whose links do not count.
  defp links({{_id, "text", base, text} = field, _subpath}, cap) do
    text = "\n" <> text
    found = if cap == :all, do: Parser.extract_all(text), else: Parser.extract(text)
    by = base - 1

    Enum.map(found, fn link ->
      Map.merge(link, %{
        target_start: link.target_start + by,
        position: link.position + by,
        field: field
      })
    end)
  end

  defp links({{_id, "file", base, file} = field, subpath}, _cap) do
    [
      %{
        target: file,
        target_raw: file,
        target_start: base,
        target_len: byte_size(file),
        alias: nil,
        anchor: anchor(subpath),
        link_type: "embed",
        form: :file,
        position: base,
        field: field
      }
    ]
  end

  defp anchor("#" <> anchor) when anchor != "", do: anchor
  defp anchor(_subpath), do: nil
end
