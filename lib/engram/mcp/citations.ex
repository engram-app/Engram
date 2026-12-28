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

  alias Engram.JsonStrings.Text
  alias Engram.KeywordStore.Shadow.Opens
  alias Engram.MCP.Handlers
  alias Engram.MCP.NotesPage
  alias Engram.MCP.Page
  alias Engram.MCP.ToolError
  alias Engram.Notes
  alias Engram.Notes.Helpers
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
         content = note.content || "",
         {:ok, text, next} <- part(content, ref.part) do
      :ok = Opens.opened(user.id, note.id)
      id = "#{vault.id}/#{note.id}"
      next_id = if next, do: id <> next
      metadata = %{"path" => note.path, "vault" => vault.name}

      reply(
        %{
          "id" => id,
          "title" => title(note.title, note.path),
          "text" => if(next_id, do: text <> goes_on(next_id), else: text),
          "url" => url(vault, note.id),
          "metadata" => if(next_id, do: Map.put(metadata, "next_id", next_id), else: metadata)
        },
        byte_size(content)
      )
    else
      {:error, :not_found} -> ToolError.error(:note_not_found, "No note has this id.")
      error -> error
    end
  end

  # In the text too: a client may keep `metadata` from the model, which would
  # then take the first part for the whole note.
  defp goes_on(next_id),
    do: "\n\n[This note goes on. For the next part, fetch the id #{next_id}]"

  # The text goes out twice (`reply/2`), so a part is half a page.
  defp part(content, at) do
    {offset, was} = at || {0, nil}

    case NotesPage.part(content, offset, was, div(Page.max_bytes(), 2)) do
      :changed ->
        ToolError.error(
          :version_conflict,
          "The note changed while you were reading it in parts. Fetch its first id again."
        )

      {:ok, text, stop, more} ->
        # An offset we never handed out can fall inside a character.
        if String.valid?(text),
          do: {:ok, text, if(more, do: "@#{stop}.#{more}")},
          else: ToolError.error(:invalid_arguments, @bad_id)
    end
  end

  defp title(title, path) when title in [nil, ""], do: Helpers.title_fallback(path || "")
  defp title(title, _path), do: title

  # The web app's own address of a note (`frontend/src/routes.ts`).
  defp url(vault, note_id), do: FrontendUrl.url("/v/#{vault.slug}/#{note_id}")

  # `read`: the bytes of the text this was made from (`JsonStrings.Text`).
  defp reply(payload, read \\ 0), do: {:ok, Text.new(Engram.Json.encode!(payload), read), payload}
end
