defmodule Engram.MCP.ShownProperties do
  @moduledoc """
  Adds the frontmatter properties the caller asked for (`properties`) to each
  note that `search_notes` or `list_folder` found, so an AI can compare notes
  without reading each one. Behind `mcp_vault_index`.

  A value is stored only as a hash outside the note, so the notes are read:
  the first 60 of a reply, in one statement per vault and 20 notes, while their
  text fits 2 MB in all, give or take one note. At most 10 properties. The reply says what it
  left out, so "none of these" is always true. A failed read leaves the reply as
  it was.
  """

  alias Engram.MCP.KeepReply
  alias Engram.MCP.VaultIndex
  alias Engram.Notes
  alias Engram.Notes.Frontmatter
  alias Engram.Notes.FrontmatterEdit
  alias Engram.Repo
  alias Engram.Search.FieldFilters
  alias Engram.Text

  @tools %{
    "search_notes" => {"results", "source_path"},
    "list_folder" => {"notes", "path"}
  }
  @notes 60
  @per_read 20
  @read_bytes 2_000_000
  @properties 10
  @value_chars 200
  @reply_bytes 8_000

  @doc "The `reply` of `tool` with the properties named in `args`, or as it was."
  @spec add(term(), String.t(), map(), map() | {:cross_vault, [map()]}, map()) :: term()
  def add({:ok, text, structured} = reply, tool, user, scope, %{"properties" => [_ | _] = names})
      when is_map_key(@tools, tool) do
    {list, path_key} = @tools[tool]
    rows = structured[list] || []
    {names, over} = names |> Enum.uniq_by(&FieldFilters.same_as/1) |> Enum.split(@properties)

    if rows != [] and VaultIndex.enabled?() do
      KeepReply.run(reply, tool, "mcp shown properties failed", fn ->
        wanted = MapSet.new(names, &FieldFilters.same_as/1)
        put(text, structured, {list, path_key}, rows, {wanted, over}, user, scope)
      end)
    else
      reply
    end
  end

  def add(reply, _tool, _user, _scope, _args), do: reply

  defp put(text, structured, {list, path_key}, rows, {wanted, over}, user, scope) do
    vaults = with %{} = vault <- scope, do: {:one, vault}
    refs = rows |> Enum.map(&ref(&1, path_key, vaults)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    found =
      Repo.with_tenant!(user.id, fn -> refs |> Enum.take(@notes) |> read(user, wanted) end)

    shown = fit(refs, found)

    rows =
      Enum.map(rows, fn row ->
        case Map.fetch(shown, ref(row, path_key, vaults)) do
          {:ok, %{} = properties} -> Map.put(row, "properties", properties)
          _ -> row
        end
      end)

    lines = Enum.join(lines(refs, shown) ++ over_line(over), "\n")
    {:ok, text <> "\n\n" <> lines, Map.put(structured, list, rows)}
  end

  defp over_line([]), do: []

  defp over_line(over) do
    named = over |> Enum.take(@properties) |> Enum.map_join(", ", &Text.truncate(&1, 60))
    more = if length(over) > @properties, do: " and more", else: ""
    ["Not looked up: #{named}#{more}. Ask for at most #{@properties} at a time."]
  end

  # `{vault, path}`: a cross-vault search can show one path from two vaults.
  defp ref(row, path_key, vaults) do
    path = row[path_key]

    vault =
      case vaults do
        {:one, vault} -> vault
        {:cross_vault, vaults} -> Enum.find(vaults, &(to_string(&1.id) == row["vault_id"]))
      end

    if is_binary(path) and vault, do: {vault, path}
  end

  defp read(refs, user, wanted) do
    reads =
      for {vault, refs} <- Enum.group_by(refs, &elem(&1, 0)),
          paths <- refs |> Enum.map(&elem(&1, 1)) |> Enum.chunk_every(@per_read),
          do: {vault, paths}

    # Every read ships its first note whatever its size, so what was read is
    # counted: past the limit the remaining vaults are left out.
    {found, _left, _reads} =
      Enum.reduce(reads, {%{}, @read_bytes, length(reads)}, fn
        _read, {found, left, n} when left <= 0 ->
          {found, left, n - 1}

        {vault, paths}, {found, left, n} ->
          {more, bytes} = read_some(user, vault, paths, max(div(left, n), 1), wanted)
          {Map.merge(found, more), left - bytes, n - 1}
      end)

    found
  end

  defp read_some(user, vault, paths, max_bytes, wanted) do
    user
    |> Notes.get_notes_within(vault, paths, max_bytes)
    |> Enum.reduce({%{}, 0}, fn {path, fetch}, {found, bytes} ->
      case fetch.() do
        %{content: content} when is_binary(content) ->
          {Map.put(found, {vault, path}, pick(content, wanted)), bytes + byte_size(content)}

        _ ->
          {found, bytes}
      end
    end)
  end

  defp pick(content, wanted) do
    with {:ok, properties} <- FrontmatterEdit.read(content) do
      for {name, value} <- Map.merge(unread(content), properties),
          FieldFilters.same_as(name) in wanted,
          into: %{},
          do: {name, short(value)}
    end
  end

  # A value that is not JSON (`date: {{date}}` in a template) as it is written:
  # `read/1` leaves the property out.
  defp unread(content) do
    with {block, _body} when is_binary(block) <- Frontmatter.split(content),
         {:ok, _order, _values, raws} <- Frontmatter.parse_for_ingest(block) do
      Map.new(raws, fn {name, raw} ->
        {name, raw |> String.split(":", parts: 2) |> List.last() |> String.trim()}
      end)
    else
      _ -> %{}
    end
  end

  defp short(value) when is_binary(value), do: Text.truncate(value, @value_chars)

  defp short(value) when is_list(value) or is_map(value) do
    json = Jason.encode!(value)
    if String.length(json) > @value_chars, do: Text.truncate(json, @value_chars), else: value
  end

  defp short(value), do: value

  # In reply order, each that still fits. The first always does, and takes at
  # most half the room, so one long note does not hide the short ones after it.
  defp fit(refs, found) do
    refs
    |> Enum.filter(&is_map_key(found, &1))
    |> Enum.reduce({%{}, 0}, fn ref, {kept, bytes} ->
      size = byte_size(line(ref, found[ref]))

      if kept != %{} and bytes + size > @reply_bytes,
        do: {kept, bytes},
        else: {Map.put(kept, ref, found[ref]), bytes + min(size, div(@reply_bytes, 2))}
    end)
    |> elem(0)
  end

  defp lines(refs, shown) do
    {have, left} = Enum.split_with(refs, &is_map_key(shown, &1))

    rest =
      if left != [],
        do: ["Left out for #{length(left)} more notes. Ask for fewer notes or properties."],
        else: []

    ["Properties:" | Enum.map(have, &line(&1, shown[&1]))] ++ rest
  end

  defp line({_vault, path}, :error), do: "- #{path}: its frontmatter cannot be read"
  defp line({_vault, path}, properties) when properties == %{}, do: "- #{path}: none of these"

  defp line({_vault, path}, properties),
    do: "- #{path}: " <> Enum.map_join(properties, "; ", fn {k, v} -> "#{k}: #{shown(v)}" end)

  defp shown(value) when is_binary(value), do: String.replace(value, ~r/\s+/u, " ")
  defp shown(value), do: Jason.encode!(value)
end
