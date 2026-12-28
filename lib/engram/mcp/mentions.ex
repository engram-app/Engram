defmodule Engram.MCP.Mentions do
  @moduledoc """
  The @ picker in ChatGPT's composer: the user types a name and picks a note
  (`openai/mentions`, https://github.com/openai/mcp-extensions/blob/main/docs/spec.md).

  ChatGPT learns the tool's name from a server capability and calls it while the
  user types, so it costs no daily interaction and no tool-call budget
  (`EngramWeb.McpController`). Names only, from `Engram.Notes.NameIndex`: no
  search is charged and no note is read. Each item is the note's MCP resource,
  the same `engram://` address `resources/read` takes.

  Behind the `mcp_mentions` flag, default off.
  """

  alias Engram.MCP.Resources

  @extension "openai/mentions"
  @tool "mention_notes"
  # A picker shows a handful. The vault cap bounds how many name indexes (or
  # recent-note reads) one keystroke can cost.
  @items 20
  @vaults 10

  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:mcp_mentions, false) == true

  @doc "Adds the capability to a handshake's `capabilities` while the flag is on."
  def declare(capabilities) do
    if enabled?() do
      mentions = %{@extension => %{"searchTool" => @tool, "searchHint" => "notes"}}
      Map.update(capabilities, "extensions", mentions, &Map.merge(&1, mentions))
    else
      capabilities
    end
  end

  @doc """
  The `mention_notes` handler, over the credential's `vaults`. `args[:client]`
  is who is typing: its newest keystroke wins.
  """
  def search(user, vaults, args) do
    items = user |> entries(vaults, String.trim(args["query"] || ""), args[:client]) |> links()
    payload = %{"items" => items}
    {:ok, Engram.Json.encode!(payload), payload}
  end

  # Nothing typed yet: the notes changed last, in any vault.
  defp entries(user, vaults, "", _client) do
    vaults
    |> Enum.take(@vaults)
    |> Enum.flat_map(fn vault ->
      {:ok, notes} = Engram.Notes.list_recent_notes(user, vault, @items)
      Enum.map(notes, &{&1.updated_at, Resources.entry(vault, &1.path, &1.title, vaults)})
    end)
    |> Enum.sort_by(&elem(&1, 0), {:desc, DateTime})
    |> Enum.map(&elem(&1, 1))
  end

  # Best of every vault first, then the second best of every vault.
  defp entries(user, vaults, query, client) do
    vaults
    |> Enum.take(@vaults)
    |> Enum.flat_map(fn vault ->
      user
      |> Resources.complete_paths(vault, query, client)
      |> Map.fetch!("values")
      |> Enum.take(@items)
      |> Enum.with_index(&{&2, Resources.entry(vault, &1, nil, vaults)})
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp links(entries),
    do: entries |> Enum.take(@items) |> Enum.map(&Map.put(&1, "type", "resource_link"))
end
