defmodule Engram.Notes.FrontmatterEdit do
  @moduledoc """
  Set, unset, add to and remove from a note's frontmatter, leaving the body
  byte for byte. Pure: text in, text out, over the `Frontmatter` codec.

  A property the edit does not name keeps its lines as written where the block
  can be cut by property: `.5` or `01234` spelled anew is another value.
  Repeating an edit changes nothing more. A block that does not read as
  properties is refused, never rewritten.
  """

  alias Engram.Notes.Frontmatter
  alias Engram.Parsers.Markdown

  @type ops :: %{
          set: map(),
          unset: [String.t()],
          add: %{String.t() => list()},
          remove: %{String.t() => list()}
        }

  @doc "The note text after `ops`, or why it was refused (a message for the caller)."
  @spec apply(String.t(), ops()) :: {:ok, String.t()} | {:error, String.t()}
  def apply(text, ops) do
    {block, body} = Frontmatter.split(text)

    with :ok <- one_op_per_key(ops),
         {:ok, order, values, raws} <- parse(block || ""),
         :ok <- readable_keys(ops, raws),
         {:ok, set} <- encode(tidy_tags(ops.set)),
         {:ok, add} <- tag_lists(ops.add),
         {:ok, remove} <- tag_lists(ops.remove),
         {:ok, values} <- merge(Map.merge(values, set), add, &add_items/2),
         {:ok, values} <- merge(values, remove, &remove_items/2) do
      values = Map.drop(values, ops.unset)
      order = Enum.filter(order, &(is_map_key(values, &1) or is_map_key(raws, &1)))
      new = values |> Map.keys() |> Enum.reject(&(&1 in order)) |> Enum.sort()
      kept = Map.merge(unnamed_spans(block || "", keys(ops)), raws)
      finish(order ++ new, values, body, [kept, raws])
    end
  end

  @doc "Whether the file at `path` can hold properties: a canvas or a base cannot."
  @spec takes?(String.t()) :: boolean()
  def takes?(path), do: path |> String.downcase() |> Markdown.data_file?() |> Kernel.not()

  @doc "The note's properties as a plain map; `%{}` when it has none that can be read."
  @spec properties(String.t()) :: map()
  def properties(text) do
    case read(text) do
      {:ok, properties} -> properties
      :error -> %{}
    end
  end

  @doc "The note's properties, `%{}` with no block, `:error` when its block cannot be read."
  @spec read(String.t()) :: {:ok, map()} | :error
  def read(text) do
    with {block, _body} when is_binary(block) <- Frontmatter.split(text),
         {:ok, _order, values, _raws} <- Frontmatter.parse_for_ingest(block) do
      {:ok, decoded(values)}
    else
      {nil, _body} -> {:ok, %{}}
      _ -> :error
    end
  end

  defp unnamed_spans(block, named) do
    case Frontmatter.source_spans(block) do
      {:ok, spans} -> Map.drop(spans, named)
      :error -> %{}
    end
  end

  # What an edit writes has to read back as the same properties over the same
  # body, or the note would lose some on its next parse. Kept lines can fail
  # that (an alias whose anchor was edited); then every value is written anew.
  defp finish(order, values, body, spellings) do
    Enum.find_value(
      spellings,
      {:error, "these properties cannot be written as frontmatter"},
      fn raws ->
        text = Frontmatter.project(order, values, body, raws)
        if reads_back?(text, order, values, body), do: {:ok, text}
      end
    )
  end

  defp reads_back?(text, [], _values, body), do: Frontmatter.split(text) == {nil, body}

  defp reads_back?(text, order, values, body) do
    with {block, ^body} when is_binary(block) <- Frontmatter.split(text),
         {:ok, ^order, written, _raws} <- Frontmatter.parse_for_ingest(block) do
      decoded(written) == decoded(values)
    else
      _ -> false
    end
  end

  defp decoded(values),
    do: Map.new(values, fn {key, json} -> {key, Engram.Json.decode!(json)} end)

  defp parse(block) do
    case Frontmatter.parse_for_ingest(block) do
      {:ok, order, values, raws} ->
        {:ok, Frontmatter.unique_order(order), values, raws}

      :error ->
        {:error,
         Frontmatter.invalid_yaml_reason(block)["message"] <>
           " Fix the block with edit_note first; nothing was written."}
    end
  end

  defp keys(ops), do: Map.keys(ops.set) ++ ops.unset ++ Map.keys(ops.add) ++ Map.keys(ops.remove)

  defp one_op_per_key(ops) do
    keys = keys(ops)

    cond do
      keys == [] ->
        {:error, "nothing to change: pass set, unset, add or remove"}

      Enum.any?(keys, &(not is_binary(&1) or String.trim(&1) == "")) ->
        {:error, "a property name must be non-empty text"}

      repeated = List.first(keys -- Enum.uniq(keys)) ->
        {:error, "#{repeated} is named more than once; use one of set, unset, add or remove"}

      true ->
        :ok
    end
  end

  defp readable_keys(ops, raws) do
    case Enum.find(keys(ops), &is_map_key(raws, &1)) do
      nil -> :ok
      key -> {:error, "#{key} holds a value that cannot be read; change it with edit_note"}
    end
  end

  defp encode(map) do
    case Frontmatter.encode_values(map) do
      {values, []} -> {:ok, values}
      {_values, [key | _]} -> {:error, "the value for #{key} cannot be stored"}
    end
  end

  defp merge(values, lists, fun) do
    Enum.reduce_while(lists, {:ok, values}, fn {key, items}, {:ok, values} ->
      case current(values, key) do
        {:ok, list} -> {:cont, {:ok, put_list(values, key, list, fun.(list, items))}}
        :error -> {:halt, {:error, "#{key} is not a list; use set"}}
      end
    end)
  end

  defp current(values, key) do
    case Engram.Json.decode!(Map.get(values, key, "[]")) do
      list when is_list(list) -> {:ok, list}
      nil -> {:ok, []}
      _scalar -> :error
    end
  end

  # An edit that changes nothing leaves the key as it was, absent included.
  defp put_list(values, _key, list, list), do: values
  defp put_list(values, key, _old, list), do: Map.put(values, key, Engram.Json.encode!(list))

  defp add_items(list, items),
    do: Enum.reduce(items, list, &if(member?(&2, &1), do: &2, else: &2 ++ [&1]))

  defp remove_items(list, items), do: Enum.reject(list, &member?(items, &1))

  # Obsidian reads tags without regard to case, and a tag is the one list
  # value people write both ways.
  defp member?(list, item), do: Enum.any?(list, &(fold(&1) == fold(item)))
  defp fold(value) when is_binary(value), do: String.downcase(value)
  defp fold(value), do: value

  defp tidy_tags(%{"tags" => tags} = set) when is_list(tags),
    do: %{set | "tags" => Enum.map(tags, &bare_tag/1)}

  defp tidy_tags(set), do: set

  defp tag_lists(%{"tags" => tags} = lists) when is_list(tags) do
    tags = Enum.map(tags, &bare_tag/1)

    if Enum.all?(tags, &(is_binary(&1) and &1 =~ ~r/[^\d\s]/u)),
      do: lists(%{lists | "tags" => tags}),
      else: {:error, "a tag must be text with at least one character that is not a digit"}
  end

  defp tag_lists(lists), do: lists(lists)

  defp lists(lists) do
    case Enum.find(lists, fn {_key, items} -> not is_list(items) end) do
      nil -> {:ok, lists}
      {key, _} -> {:error, "add and remove take a list of values for #{key}"}
    end
  end

  defp bare_tag("#" <> tag), do: tag
  defp bare_tag(tag), do: tag
end
