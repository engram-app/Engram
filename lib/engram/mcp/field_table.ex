defmodule Engram.MCP.FieldTable do
  @moduledoc "One row per property (`Engram.Notes.FieldCatalog`), as `list_properties` and the folder overview show them."

  alias Engram.Text

  @doc "The row of `field` with its `values` most used values, each cut at `chars`."
  @spec row(Engram.Notes.FieldCatalog.field(), pos_integer(), pos_integer() | :all) :: String.t()
  def row(field, values, chars \\ :all) do
    range =
      [field.number_range, field.date_range]
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join("; ", &"#{&1.min} to #{&1.max}")

    used =
      field.values
      |> Enum.take(values)
      |> Enum.map_join(", ", &"#{short(&1.value, chars)} (#{&1.count})")

    kinds = Enum.join(field.kinds, ", ") <> if(field.list, do: " (list)", else: "")
    name = short(field.name, chars)
    "| " <> Enum.map_join([name, kinds, field.note_count, range, used], " | ", &cell/1) <> " |"
  end

  @doc "User text kept inside its table cell."
  @spec cell(term()) :: String.t()
  def cell(value) do
    value
    |> to_string()
    |> String.replace(["\\", "|", "\r", "\n"], fn
      "\\" -> "\\\\"
      "|" -> "\\|"
      _ -> " "
    end)
  end

  @doc "A property's value on one line, cut at `chars`: text as it is, the rest as JSON."
  @spec value(term(), pos_integer() | :all) :: String.t()
  def value(value, chars \\ :all)
  def value(value, chars) when is_binary(value), do: value |> one_line() |> short(chars)
  def value(value, chars), do: value |> Engram.Json.encode!() |> short(chars)

  defp one_line(text), do: String.replace(text, ~r/\s+/u, " ")

  defp short(text, :all), do: text

  defp short(text, chars) do
    cut = Text.truncate(text, chars)
    if cut == text, do: text, else: cut <> "..."
  end
end
