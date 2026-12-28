defmodule Engram.MCP.Resources do
  @moduledoc """
  MCP resources: notes a user attaches by hand (Claude Desktop's + menu,
  Claude Code's `@`). One template, `engram://{vault}/{+path}`, where the
  vault is its slug and the path is percent-encoded per segment.

  Plus one static MCP Apps resource, `ui://engram/upload` (spec 2026-12-18
  section 6.1): the upload widget `upload_attachment` declares in its
  `_meta.ui`. Whether it is served is the controller's call
  (`UploadLinks.enabled?(:widget)`); this module only builds it.

  Pure helpers. Vault resolution and the credential scope check stay in
  `EngramWeb.McpController`, the one place tool calls already enforce them.
  """

  alias Engram.Notes
  alias Engram.Notes.NameIndex

  require Logger

  @scheme "engram://"
  @template "engram://{vault}/{+path}"
  @mime "text/markdown"
  # Pages walk one vault at a time, newest first, keyset on (updated_at, id).
  # A note edited mid-walk jumps to the front and is not revisited this walk.
  @page_size 50
  # Spec cap for completion values.
  @max_completions 100

  def template_uri, do: @template

  # ── MCP Apps: the upload widget ────────────────────────────────────

  @app_uri "ui://engram/upload"
  @app_mime "text/html;profile=mcp-app"
  # The built page's `<meta name="engram-api-base">` carries this where its API
  # origin goes; filled in per deployment, so one build serves every install.
  # Only that attribute: the inlined bundle holds the bare literal too (its
  # own "still a placeholder?" check), and filling that turns the check into
  # `base !== base`, so the page would never set its API base.
  @api_base_attr ~s(content="__ENGRAM_API_BASE__")
  # `<meta name="engram-storage-probe">`: the presigned bucket root the page
  # probes for CORS before it spends the single-use token (empty when the
  # store does not presign). Same one-attribute fill as the API base.
  @storage_probe_attr ~s(content="__ENGRAM_STORAGE_PROBE__")

  @doc "The upload widget's URI, the one `upload_attachment` declares."
  def app_uri, do: @app_uri

  @doc "Whether `uri` names an MCP Apps resource (scheme `ui://`, any case)."
  def app_uri?(<<scheme::binary-size(5), _::binary>>), do: String.downcase(scheme) == "ui://"
  def app_uri?(_uri), do: false

  @doc "The widget's `resources/list` entry."
  def app_entry do
    %{
      "uri" => @app_uri,
      "name" => "upload",
      "title" => "Upload files",
      "description" => "An inline uploader for the one-time link upload_attachment returns.",
      "mimeType" => @app_mime
    }
  end

  @doc """
  `resources/read` of an MCP Apps URI: the widget HTML (one file, its script
  and the engram_core WASM inlined, so no `resourceDomains`), with the API
  and storage origins as CSP `connectDomains`. `:error` for any other
  `ui://` URI or when the build is missing. Static: no user data, no token
  (the token reaches the view in the tool result's `_meta`).
  """
  def app_contents(@app_uri) do
    case widget_html() do
      {:ok, text} ->
        api = EngramWeb.ApiUrl.base()

        {:ok,
         %{
           "contents" => [
             %{
               "uri" => @app_uri,
               "mimeType" => @app_mime,
               "text" => text,
               "_meta" => %{
                 "ui" => %{
                   "csp" => %{
                     "connectDomains" => Enum.uniq([api | EngramWeb.CSP.storage_origins()]),
                     "resourceDomains" => []
                   },
                   "prefersBorder" => true
                 },
                 # ChatGPT needs the app's origin to submit a UI. Not
                 # `ui.domain`: Claude checks that key against its own sandbox
                 # host and shows an error in place of the widget.
                 "openai/widgetDomain" => EngramWeb.FrontendUrl.base()
               }
             }
           ]
         }}

      :error ->
        :error
    end
  end

  def app_contents(_uri), do: :error

  # The frontend build writes it (`bun run build:widget`); the test env points
  # `:mcp_upload_widget_html` at a stand-in. Read and filled once per path, API
  # base and storage probe URL per node, so a read does not rescan the ~1 MB page.
  # Sobelow's traversal check flags any File.read of a variable; this path is
  # app config or the release's own priv dir, never request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp widget_html do
    path =
      Application.get_env(:engram, :mcp_upload_widget_html) ||
        Application.app_dir(:engram, "priv/static/mcp-app/upload.html")

    client_base = EngramWeb.ApiUrl.client_base()
    storage_probe = storage_probe_url()
    key = {__MODULE__, :widget_html, path, client_base, storage_probe}

    case :persistent_term.get(key, nil) do
      nil ->
        case File.read(path) do
          {:ok, html} ->
            filled =
              html
              |> fill_attr(@api_base_attr, client_base)
              |> fill_attr(@storage_probe_attr, storage_probe)

            :persistent_term.put(key, filled)
            {:ok, filled}

          {:error, reason} ->
            Logger.warning(
              "mcp upload widget build missing",
              Engram.Logger.Metadata.with_category(:warning, :http, reason: reason)
            )

            :error
        end

      html ->
        {:ok, html}
    end
  end

  # The CSP's storage origins decide whether the store presigns at all; the
  # probe then needs the bucket path under that origin.
  defp storage_probe_url do
    case EngramWeb.CSP.storage_origins() do
      [] -> ""
      [_origin] -> Engram.Storage.S3.presign_bucket_url()
    end
  end

  defp fill_attr(html, attr, value),
    do: String.replace(html, attr, ~s(content="#{Plug.HTML.html_escape(value)}"), global: false)

  def template do
    %{
      "uriTemplate" => @template,
      "name" => "note",
      "title" => "Vault note",
      "description" => "A note from one of your vaults. Pick the vault, then search by path.",
      "mimeType" => @mime
    }
  end

  @doc """
  One page of notes across `vaults`, newest first within each vault. The
  cursor names a vault by id, and only ids in `vaults` (the credential's
  accessible set) decode, so a cursor cannot widen scope. `:error` on a bad
  cursor.
  """
  def list(_user, [], nil), do: {:ok, %{"resources" => []}}

  def list(user, vaults, cursor) do
    with {:ok, index, before} <- decode_cursor(cursor, vaults),
         do: {:ok, page(user, vaults, index, before)}
  end

  # A page fills across vaults: an exhausted or empty vault rolls straight
  # into the next one, so a short page means every remaining vault is done.
  defp page(user, vaults, index, before, acc \\ []) do
    vault = Enum.at(vaults, index)
    room = @page_size - length(acc)
    {:ok, notes} = Notes.list_recent_notes(user, vault, room + 1, before: before)
    {taken, more} = Enum.split(notes, room)
    acc = acc ++ entries(vault, taken, vaults)
    next_vault = Enum.at(vaults, index + 1)

    cond do
      more != [] -> result(acc, encode_cursor(vault, List.last(taken)))
      next_vault && length(acc) < @page_size -> page(user, vaults, index + 1, nil, acc)
      next_vault -> result(acc, encode_cursor(next_vault, nil))
      true -> result(acc, nil)
    end
  end

  defp result(resources, nil), do: %{"resources" => resources}
  defp result(resources, cursor), do: %{"resources" => resources, "nextCursor" => cursor}

  defp entries(vault, notes, vaults) do
    Enum.map(notes, &entry(vault, &1.path, &1.title, vaults))
  end

  @doc "One note as a resource. Its name says which of `vaults` it is in when there are several."
  def entry(vault, path, title, vaults) do
    %{
      "uri" => uri(vault, path),
      "name" => if(match?([_, _ | _], vaults), do: "#{vault.name} › #{path}", else: path),
      "title" => title || path,
      "mimeType" => @mime
    }
  end

  # `{v}` starts a vault from the top; `{v, u, i}` continues after the note
  # with that updated_at and id.
  defp encode_cursor(vault, nil), do: pack(%{"v" => vault.id})

  defp encode_cursor(vault, note),
    do: pack(%{"v" => vault.id, "u" => DateTime.to_iso8601(note.updated_at), "i" => note.id})

  defp pack(map), do: Base.url_encode64(Engram.Json.encode!(map), padding: false)

  defp decode_cursor(nil, _vaults), do: {:ok, 0, nil}

  defp decode_cursor(cursor, vaults) when is_binary(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, %{"v" => vault_id} = fields} <- Engram.Json.decode(json),
         index when is_integer(index) <- Enum.find_index(vaults, &(&1.id == vault_id)),
         {:ok, before} <- decode_position(fields) do
      {:ok, index, before}
    else
      _ -> :error
    end
  end

  defp decode_cursor(_cursor, _vaults), do: :error

  defp decode_position(%{"u" => u, "i" => i} = fields)
       when is_binary(u) and is_binary(i) and map_size(fields) == 3 do
    with {:ok, updated_at, 0} <- DateTime.from_iso8601(u),
         {:ok, id} <- Ecto.UUID.cast(i) do
      {:ok, {updated_at, id}}
    else
      _ -> :error
    end
  end

  defp decode_position(fields) when map_size(fields) == 1, do: {:ok, nil}
  defp decode_position(_fields), do: :error

  def contents(uri, note),
    do: %{"contents" => [%{"uri" => uri, "mimeType" => @mime, "text" => note.content || ""}]}

  def uri(vault, path) do
    @scheme <> vault.slug <> "/" <> Notes.PathSanitizer.url_encode(path)
  end

  @doc """
  Splits a note URI into `{vault_slug, path}`. `:error` for anything else.
  The scheme is case-insensitive (RFC 3986); the slug is matched exactly.
  """
  def parse(<<scheme::binary-size(9), rest::binary>>) do
    with true <- String.downcase(scheme) == @scheme,
         [ref, encoded] when ref != "" and encoded != "" <- String.split(rest, "/", parts: 2),
         {:ok, path} <- decode(encoded) do
      {:ok, ref, path}
    else
      _ -> :error
    end
  end

  def parse(_uri), do: :error

  @doc """
  The vault in `vaults` (the credential's accessible set) with this slug.
  Slug only: a display name can collide with another vault's slug, and a
  listed URI must read the vault it was listed from. Out of scope and
  nonexistent are the same `:error`, so no existence oracle.
  """
  def find_vault(vaults, slug) do
    case Enum.find(vaults, &(&1.slug == slug)) do
      nil -> :error
      vault -> {:ok, vault}
    end
  end

  defp decode(encoded) do
    {:ok, URI.decode(encoded)}
  rescue
    ArgumentError -> :error
  end

  def complete_vaults(vaults, value) do
    needle = String.downcase(value)

    vaults
    |> Enum.map(& &1.slug)
    |> Enum.filter(&String.starts_with?(String.downcase(&1), needle))
    |> completion()
  end

  # Fuzzy over path and title in the vault's native name index
  # (`Engram.Notes.NameIndex`): built once per vault, then patched live.
  def complete_paths(user, vault, value, client \\ nil) do
    case NameIndex.search(user, vault, value, @max_completions, client) do
      {:ok, paths, total} ->
        %{"values" => paths, "total" => total, "hasMore" => total > length(paths)}

      _superseded_or_error ->
        completion([])
    end
  end

  def completion(values) do
    %{
      "values" => Enum.take(values, @max_completions),
      "total" => length(values),
      "hasMore" => length(values) > @max_completions
    }
  end
end
