defmodule Engram.MCP.FolderOverview do
  @moduledoc """
  What a folder (or a whole vault) looks like, for an AI asked to organize it
  or to write its index (`list_folder` with `overview`): the folders below, the
  tags and properties in use and how many notes carry them, and how notes are
  named. Facts only; it suggests no rule.

  Its cost does not grow with the folder: notes are judged by the newest
  200, found by the vault's recency index, and folders come from the map
  `list_folder` already caches. Properties come from the search index, so a
  note edited a moment ago can be missing from them.
  """

  import Ecto.Query, only: [dynamic: 2]

  alias Engram.Folders.Rows
  alias Engram.Notes
  alias Engram.Notes.FieldCatalog
  alias Engram.Repo
  alias Engram.Text

  @notes 200
  @names 20
  @tags 20
  @properties 30
  @values 8
  @value_chars 60
  @folder_lines 200
  @index_lines 100
  @levels 2
  # Folders side by side past this are alike (one per client, one per month):
  # a few stand for the rest.
  @siblings 12
  @examples 5
  # As a search scope (`Engram.Vector.Qdrant.max_ids/0`).
  @scope_folders 2_048

  @doc """
  The overview of `folder` ("" = the vault) as text. `folders` is every folder
  of the vault with the number of notes directly inside.
  """
  @spec text(map(), map(), String.t(), %{String.t() => non_neg_integer()}, [String.t()]) ::
          String.t()
  def text(user, vault, folder, folders, indexed) do
    below = Map.filter(folders, fn {path, _count} -> path == folder or under?(path, folder) end)
    total = below |> Map.values() |> Enum.sum()
    notes = newest(user, vault, folder)
    {:ok, fields} = FieldCatalog.of_notes(user, vault, Enum.map(notes, & &1.id), @values)

    [
      "**Overview of:** #{if folder == "", do: "the whole vault", else: folder}",
      "**Notes here and below:** #{total}#{sampled(total, length(notes))}",
      folder_lines(below, folder, MapSet.new(indexed)),
      tag_line(notes),
      property_table(fields, length(notes)),
      name_lines(notes)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp sampled(total, read) when read < total,
    do: ". Tags, properties and names below are from the newest #{read}"

  defp sampled(_total, _read), do: ""

  defp newest(user, vault, ""), do: recent(user, vault, [])

  defp newest(user, vault, folder) do
    ids =
      Repo.with_tenant!(user.id, fn -> Rows.subtree_refs(user, vault.id, [folder]) end)
      |> Enum.take(@scope_folders)
      |> Enum.map(& &1.id)

    if ids == [], do: [], else: recent(user, vault, where: dynamic([n], n.folder_ref_id in ^ids))
  end

  defp recent(user, vault, opts) do
    {:ok, notes} = Notes.list_recent_notes(user, vault, @notes, opts)
    notes
  end

  defp under?(_path, ""), do: true
  defp under?(path, folder), do: String.starts_with?(path, folder <> "/")

  # ---- folders -------------------------------------------------------------

  @doc false
  # The folders with an index first: they are where the rules change. Then the
  # tree, two levels down, each with every note below it.
  def folder_lines(below, folder, indexed) do
    paths = below |> Map.keys() |> Enum.reject(&(&1 in ["", folder]))

    if paths != [] do
      totals = totals(below, folder)
      by_parent = totals |> Map.keys() |> Enum.group_by(&Rows.parent_path/1)

      tree =
        folder
        |> siblings(by_parent, totals)
        |> Enum.flat_map(fn {path, line} ->
          [
            line
            | if(path,
                do: for({_, sub} <- siblings(path, by_parent, totals), do: "  " <> sub),
                else: []
              )
          ]
        end)

      Enum.join(
        ["**Folders:** #{length(paths)}, with the notes in and below each"] ++
          capped(tree, @folder_lines) ++ own_index(paths, indexed),
        "\n"
      )
    end
  end

  defp own_index(paths, indexed) do
    case paths |> Enum.filter(&(&1 in indexed)) |> Enum.sort() do
      [] ->
        []

      own ->
        ["", "**Folders with their own index:**"] ++
          capped(Enum.map(own, &"- #{&1}"), @index_lines)
    end
  end

  defp capped(lines, max) do
    rest = length(lines) - max
    Enum.take(lines, max) ++ if(rest > 0, do: ["- and #{rest} more lines"], else: [])
  end

  # `%{path => notes in and below it}` for the folders up to `@levels` down.
  defp totals(below, folder) do
    base = folder |> String.split("/", trim: true) |> length()

    for {path, count} <- below, path != "", end_at <- ends(path, base), reduce: %{} do
      acc -> Map.update(acc, binary_part(path, 0, end_at), count, &(&1 + count))
    end
  end

  # Where `path`'s first `@levels` folders past `base` end.
  defp ends(path, base) do
    slashes = for {at, _} <- :binary.matches(path, "/"), do: at
    Enum.slice(slashes ++ [byte_size(path)], base, @levels)
  end

  # `{path, line}` each; the line that stands for the rest has no path.
  defp siblings(parent, by_parent, totals) do
    paths = by_parent |> Map.get(parent, []) |> Enum.sort()

    {kept, rest} =
      if length(paths) > @siblings, do: Enum.split(paths, @examples), else: {paths, []}

    lines = Enum.map(kept, &{&1, "- #{&1} (#{totals[&1]})"})
    where = if parent == "", do: "at the top", else: "in #{parent}"

    if rest == [],
      do: lines,
      else:
        lines ++ [{nil, "- #{length(rest)} more #{where} (#{Enum.sum_by(rest, &totals[&1])})"}]
  end

  # ---- notes ---------------------------------------------------------------

  defp tag_line(notes) do
    counts =
      notes
      |> Enum.flat_map(&Enum.uniq(&1.tags || []))
      |> Enum.frequencies()
      |> Enum.sort_by(fn {tag, count} -> {-count, tag} end)

    if counts != [] do
      rest = length(counts) - @tags
      shown = counts |> Enum.take(@tags) |> Enum.map_join(", ", fn {t, n} -> "#{t} #{n}" end)

      "**Tags**, of #{length(notes)} notes: #{shown}" <>
        if(rest > 0, do: ", #{rest} more", else: "")
    end
  end

  defp property_table(fields, read) do
    fields = Enum.reject(fields, &(&1.name == "tags"))

    if fields != [] do
      rows =
        for f <- Enum.take(fields, @properties),
            do:
              "| #{cell(f.name)} | #{f.note_count} | #{Enum.join(f.kinds, ", ")} | #{in_use(f)} |"

      rest = length(fields) - @properties

      Enum.join(
        [
          "**Properties**, of #{read} notes:",
          "",
          "| Name | Notes | Kinds | In use |",
          "|---|---|---|---|"
        ] ++
          rows ++ if(rest > 0, do: ["", "#{rest} more properties."], else: []),
        "\n"
      )
    end
  end

  defp in_use(field) do
    range =
      for %{min: min, max: max} <- [field.number_range, field.date_range], do: "#{min} to #{max}"

    values = Enum.map(field.values, &"#{cell(&1.value)} (#{&1.count})")
    Enum.join(range ++ values, ", ")
  end

  # User text inside a table cell.
  defp cell(value) do
    short = Text.truncate(value, @value_chars)
    short = if short == value, do: short, else: short <> "..."
    short |> String.replace(~r/\s+/, " ") |> String.replace("|", "\\|")
  end

  defp name_lines([]), do: nil

  defp name_lines(notes) do
    names = notes |> Enum.take(@names) |> Enum.map(&"- #{&1.path}")
    Enum.join(["**Newest notes:**" | names], "\n")
  end
end
