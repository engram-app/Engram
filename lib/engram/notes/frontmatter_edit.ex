defmodule Engram.Notes.FrontmatterEdit do
  @moduledoc """
  Set, unset, add to and remove from a note's frontmatter, leaving the body
  byte for byte. Pure: text in, text out, over the `Frontmatter` codec.

  Repeating an edit changes nothing more. A block that does not read as
  properties is refused, never rewritten.
  """

  alias Engram.Notes.Frontmatter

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
      finish(order ++ new, values, body, raws, block)
    end
  end

  @doc "The note's properties as a plain map; `%{}` when it has none that can be read."
  @spec properties(String.t()) :: map()
  def properties(text) do
    with {block, _body} when is_binary(block) <- Frontmatter.split(text),
         {:ok, _order, values, _raws} <- Frontmatter.parse_for_ingest(block) do
      Map.new(values, fn {key, json} -> {key, Jason.decode!(json)} end)
    else
      _ -> %{}
    end
  end

  # What an edit writes has to read back as the same properties, or the note
  # would lose them on its next parse.
  defp finish(order, values, body, raws, block) do
    text = Frontmatter.project(order, values, body, raws)

    case {order, Frontmatter.split(text)} do
      {[], _} when is_nil(block) or body == text ->
        {:ok, text}

      {_, {written, ^body}} when is_binary(written) ->
        if match?({:ok, ^order, _, _}, Frontmatter.parse_for_ingest(written)),
          do: {:ok, text},
          else: {:error, "these properties cannot be written as frontmatter"}

      _ ->
        {:error, "these properties cannot be written as frontmatter"}
    end
  end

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
    case Jason.decode!(Map.get(values, key, "[]")) do
      list when is_list(list) -> {:ok, list}
      nil -> {:ok, []}
      _scalar -> :error
    end
  end

  # An edit that changes nothing leaves the key as it was, absent included.
  defp put_list(values, _key, list, list), do: values
  defp put_list(values, key, _old, list), do: Map.put(values, key, Jason.encode!(list))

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
