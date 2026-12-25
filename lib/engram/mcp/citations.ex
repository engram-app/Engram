defmodule Engram.MCP.Citations do
  @moduledoc """
  `search` and `fetch`, the two tools ChatGPT's company knowledge and
  citations look for by name and shape (https://developers.openai.com/api/docs/mcp):

    * `search(query)` -> `{results: [{id, title, url}]}`
    * `fetch(id)` -> `{id, title, text, url, metadata}`

  Each reply is `structuredContent` and the same JSON as text, as OpenAI asks.
  Thin on purpose: ranking is `Engram.Search`, reading is `Engram.Notes`.
  Listed for ChatGPT only (`Engram.MCP.Tools.wire_chatgpt/0`), behind the
  `mcp_search_fetch` flag, default off.

  An `id` is `<vault id>/<note id>`, so it survives a rename and names its own
  vault: neither tool takes `vault_id`. The id of a later part of a long note
  ends in `@<offset>.<hash>` (`Engram.MCP.NotesPage`).
  """

  alias Engram.KeywordStore.Shadow.Opens
  alias Engram.MCP.Handlers
  alias Engram.MCP.NotesPage
  alias Engram.MCP.Page
  alias Engram.MCP.ToolError
  alias Engram.Notes
  alias Engram.Search
  alias EngramWeb.FrontendUrl

  @results 10
  @uuid "[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
  @bad_id "Unknown id: pass an id exactly as search or fetch returned it."

  @type ref :: %{
          vault_id: String.t(),
          note_id: String.t(),
          part: {non_neg_integer(), String.t()} | nil
        }

  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:mcp_search_fetch, false) == true

  @doc "The vault, note and part an `id` names."
  @spec parse_id(term()) :: {:ok, ref()} | {:error, {ToolError.code(), String.t()}}
  def parse_id(id) when is_binary(id) do
    case Regex.run(~r/\A(#{@uuid})\/(#{@uuid})(?:@(\d{1,9})\.([\w-]{12}))?\z/, id) do
      [_, vault_id, note_id] ->
        {:ok, %{vault_id: vault_id, note_id: note_id, part: nil}}

      [_, vault_id, note_id, offset, hash] ->
        {:ok, %{vault_id: vault_id, note_id: note_id, part: {String.to_integer(offset), hash}}}

      nil ->
        ToolError.error(:invalid_arguments, @bad_id)
    end
  end

  def parse_id(_id), do: ToolError.error(:invalid_arguments, @bad_id)

  @doc "The `search` handler, over one vault or `{:cross_vault, vaults}`."
  def search(user, scope, args) do
    query = String.trim(args["query"] || "")
    {vault, vaults, scope_opts} = scope(scope)

    opts =
      Handlers.build_search_opts(%{"limit" => @results}) ++ [group_by_note: true] ++ scope_opts

    if query == "" do
      ToolError.error(:invalid_arguments, "query must not be blank")
    else
      case Search.search(user, vault, query, opts) do
        {:ok, results} -> reply(%{"results" => rows(results, vaults)})
        error -> Handlers.render_search(error, %{})
      end
    end
  end

  defp scope({:cross_vault, vaults}), do: {nil, vaults, Handlers.cross_vault_opts(vaults)}
  defp scope(vault), do: {vault, [vault], []}

  @doc false
  # A hit with no note row has nothing to open or fetch: its note is gone, or
  # was written a moment ago.
  def rows(results, vaults) do
    by_id = Map.new(vaults, &{to_string(&1.id), &1})

    for r <- results, note_id = r[:note_id], vault = by_id[to_string(r[:vault_id])] do
      %{
        "id" => "#{vault.id}/#{note_id}",
        "title" => title(r[:title], r[:source_path]),
        "url" => url(vault, note_id)
      }
    end
  end

  @doc "The `fetch` handler. `args[:ref]` is the parsed id, its vault already checked."
  def fetch(user, vault, %{ref: ref}) do
    with {:ok, note} <- Notes.get_note_by_id(user, vault, ref.note_id),
         {:ok, text, next} <- part(note.content || "", ref.part) do
      :ok = Opens.opened(user.id, note.id)
      id = "#{vault.id}/#{note.id}"
      metadata = %{"path" => note.path, "vault" => vault.name}

      reply(%{
        "id" => id,
        "title" => title(note.title, note.path),
        "text" => text,
        "url" => url(vault, note.id),
        "metadata" => if(next, do: Map.put(metadata, "next_id", id <> next), else: metadata)
      })
    else
      {:error, :not_found} -> ToolError.error(:note_not_found, "No note has this id.")
      error -> error
    end
  end

  # The text goes out twice (`reply/1`), so a part is half a page.
  defp part(content, at) do
    hash = NotesPage.hash(content)
    {offset, was} = at || {0, hash}

    cond do
      was != hash ->
        ToolError.error(
          :version_conflict,
          "The note changed while you were reading it in parts. Fetch its first id again."
        )

      offset > byte_size(content) ->
        ToolError.error(:invalid_arguments, @bad_id)

      true ->
        {text, stop} = NotesPage.cut(content, offset, div(Page.max_bytes(), 2))

        # An offset we never handed out can fall inside a character.
        if String.valid?(text),
          do: {:ok, text, if(stop < byte_size(content), do: "@#{stop}.#{hash}")},
          else: ToolError.error(:invalid_arguments, @bad_id)
    end
  end

  defp title(title, path) when title in [nil, ""], do: Path.basename(path || "", ".md")
  defp title(title, _path), do: title

  # The web app's own address of a note (`frontend/src/routes.ts`).
  defp url(vault, note_id), do: FrontendUrl.url("/v/#{vault.slug}/#{note_id}")

  defp reply(payload), do: {:ok, Jason.encode!(payload), payload}
end
