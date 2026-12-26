defmodule Engram.MCP.ShownProperties do
  @moduledoc """
  Adds the frontmatter properties the caller asked for (`properties`) to each
  note that `search_notes` or `list_folder` found, so an AI can compare notes
  without reading each one. Behind `mcp_vault_index`.

  A value is stored only as a hash outside the note, so the notes are read:
  the first 60 of a reply, in one statement per 20, while their stored
  text fits 2 MB. The reply says which notes it did not get to. A failed read
  leaves the reply as it was.
  """

  alias Engram.Logger.Metadata
  alias Engram.MCP.VaultIndex
  alias Engram.Notes
  alias Engram.Notes.FrontmatterEdit
  alias Engram.Notes.KeyAliases
  alias Engram.Notes.OkfFields
  alias Engram.Repo
  alias Engram.Text

  require Logger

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
  def add({:ok, text, structured} = reply, tool, user, scope, %{"properties" => names})
      when is_map_key(@tools, tool) do
    {list, path_key} = @tools[tool]
    rows = structured[list] || []
    # A hidden parameter, so nothing has checked that it is a list.
    wanted = names |> List.wrap() |> wanted()

    if rows != [] and wanted != [] and VaultIndex.enabled?(),
      do: put(text, structured, {list, path_key}, rows, wanted, user, scope),
      else: reply
  catch
    _kind, reason ->
      Logger.error(
        "mcp shown properties failed",
        Metadata.with_category(:error, :http,
          tool: tool,
          reason_label: Engram.Telemetry.error_kind(reason)
        )
      )

      reply
  end

  def add(reply, _tool, _user, _scope, _args), do: reply

  defp put(text, structured, {list, path_key}, rows, wanted, user, scope) do
    vaults = with %{} = vault <- scope, do: {:one, vault}
    refs = rows |> Enum.map(&ref(&1, path_key, vaults)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    found =
      Repo.with_tenant!(user.id, fn -> refs |> Enum.take(@notes) |> read(user, wanted) end)

    shown = fit(refs, found)

    rows =
      Enum.map(rows, fn row ->
        case Map.fetch(shown, ref(row, path_key, vaults)) do
          {:ok, properties} -> Map.put(row, "properties", properties)
          :error -> row
        end
      end)

    {:ok, text <> "\n\n" <> lines(refs, shown), Map.put(structured, list, rows)}
  end

  defp wanted(names),
    do:
      names
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&fold/1)
      |> Enum.uniq()
      |> Enum.take(@properties)

  # As the filters fold a name, so `Status` and a localized `type` match too.
  defp fold(name), do: KeyAliases.canonical(name) || OkfFields.normalize_type(name)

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
    share = div(@read_bytes, max(1, ceil(length(refs) / @per_read)))

    for {vault, refs} <- Enum.group_by(refs, &elem(&1, 0)),
        paths <- refs |> Enum.map(&elem(&1, 1)) |> Enum.chunk_every(@per_read),
        {path, fetch} <- Notes.get_notes_within(user, vault, paths, share),
        %{content: content} when is_binary(content) <- [fetch.()],
        into: %{},
        do: {{vault, path}, pick(content, wanted)}
  end

  defp pick(content, wanted) do
    for {name, value} <- FrontmatterEdit.properties(content),
        fold(name) in wanted,
        into: %{},
        do: {name, short(value)}
  end

  defp short(value) when is_binary(value), do: Text.truncate(value, @value_chars)

  defp short(value) when is_list(value) or is_map(value) do
    json = Jason.encode!(value)
    if String.length(json) > @value_chars, do: Text.truncate(json, @value_chars), else: value
  end

  defp short(value), do: value

  # In reply order, while they fit.
  defp fit(refs, found) do
    refs
    |> Enum.filter(&is_map_key(found, &1))
    |> Enum.reduce_while({%{}, 0}, fn ref, {kept, bytes} ->
      bytes = bytes + byte_size(line(ref, found[ref]))

      if bytes > @reply_bytes,
        do: {:halt, {kept, bytes}},
        else: {:cont, {Map.put(kept, ref, found[ref]), bytes}}
    end)
    |> elem(0)
  end

  defp lines(refs, shown) do
    {have, left} = Enum.split_with(refs, &is_map_key(shown, &1))

    rest =
      if left != [],
        do: ["Not read for #{length(left)} more notes. Ask for fewer at a time."],
        else: []

    Enum.join(["Properties:" | Enum.map(have, &line(&1, shown[&1]))] ++ rest, "\n")
  end

  defp line({_vault, path}, properties) when properties == %{}, do: "- #{path}: none of these"

  defp line({_vault, path}, properties),
    do: "- #{path}: " <> Enum.map_join(properties, "; ", fn {k, v} -> "#{k}: #{shown(v)}" end)

  defp shown(value) when is_binary(value), do: String.replace(value, ~r/\s+/u, " ")
  defp shown(value), do: Jason.encode!(value)
end
