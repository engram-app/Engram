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
  alias Engram.Notes.{CanvasCodec, CrdtBridge, Frontmatter}

  @typedoc "A field that holds links: its card's id, its name, its offset, its text."
  @type field :: {String.t(), String.t(), non_neg_integer(), String.t()}

  @doc "The links to store for a note at `path` whose text is `text`, capped as `Parser.extract/1`."
  @spec extract(String.t(), String.t() | nil) :: [map()]
  def extract(text, path) do
    {:all, links} = extract(text, path, &Frontmatter.parse_for_ingest/1)
    links
  end

  @doc """
  `extract/2` for a reader that cannot wait: `{:body, links}`, without the
  property links, when those need the slow YAML parser or the block is past
  what that one takes (32 KB). A property link costs several body links to read.
  """
  @spec extract_fast(String.t(), String.t() | nil) :: {:all | :body, [map()]}
  def extract_fast(text, path) do
    extract(text, path, fn block ->
      if Frontmatter.too_large?(block), do: :slow, else: Frontmatter.parse_fast(block)
    end)
  end

  defp extract(text, path, read) do
    with :canvas <- CrdtBridge.shape(path),
         {:ok, %{nodes: nodes}} <- CanvasCodec.parse(text) do
      # A stream: a board never holds all its links at once.
      links =
        nodes
        |> Enum.map(&{&1["id"], &1})
        |> fields()
        |> Stream.flat_map(&links(&1, :capped))
        |> Stream.map(&Map.delete(&1, :field))
        |> Parser.cap()

      {:all, links}
    else
      :text -> extract_text(text, read)
      # A board that is not valid canvas JSON is read as the text it is.
      _ -> {:all, Parser.extract(text)}
    end
  end

  @doc """
  Every link of `cards` (`{id, node}`), uncapped, for the rename rewrite. Each
  carries the `:field` it was found in.
  """
  @spec occurrences([{String.t(), map()}]) :: [map()]
  def occurrences(cards), do: cards |> fields() |> Enum.flat_map(&links(&1, :all))

  defp extract_text(text, read) do
    case PropertyLinks.of_text(text, read) do
      :slow -> {:body, Parser.extract(text)}
      [] -> {:all, Parser.extract(text)}
      links -> {:all, Parser.cap(links ++ Parser.extract(text))}
    end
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
